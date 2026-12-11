import FCCore
import Foundation
import NaturalLanguage

/// 优先保留完整句子，过长时才在分句标点或词边界拆开。
public enum SubtitleSplitter {
    public static let maxCharacters = 24
    private static let maxLatinCharacters = 42
    private static let maxRecognitionGap = Time(seconds: 0.18)
    private static let speechPause = Time(seconds: 0.4)
    private static let clauseSeparators: Set<Character> = [",", ";", ":", "，", "；", "：", "、"]
    private static let sentenceEndings: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
    private static let edgePunctuation = CharacterSet(charactersIn: ",.!?;:，。！？；：、…").union(.whitespacesAndNewlines)
    private static let latinWord = #/[\p{Latin}\p{Nd}]+(?:['’\-‐‑][\p{Latin}\p{Nd}]+)*/#
    private static let eastAsianText = #/[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]/#

    static func splitTimed(_ segments: [(segment: TranscriptSegment, words: [TranscriptSegment])]) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var timed: [TranscriptSegment] = []
        var fallback: [TranscriptSegment] = []

        for (segment, words) in segments.sorted(by: { $0.segment.start < $1.segment.start }) {
            guard let matched = match(words: words, to: segment.text), let first = matched.first else {
                result.append(contentsOf: splitWords(timed))
                timed.removeAll(keepingCapacity: true)
                fallback.append(segment)
                continue
            }
            if !fallback.isEmpty {
                result.append(contentsOf: split(fallback))
                fallback.removeAll(keepingCapacity: true)
            }
            if let previous = timed.last {
                let gap = first.start - previous.end
                let left = previous.text.last { !$0.isWhitespace }
                if gap >= speechPause || first.start < previous.start || left.map(sentenceEndings.contains) == true {
                    result.append(contentsOf: splitWords(timed))
                    timed.removeAll(keepingCapacity: true)
                }
            }
            timed.append(contentsOf: matched)
        }
        result.append(contentsOf: splitWords(timed))
        result.append(contentsOf: split(fallback))
        return result.sorted { $0.start < $1.start }
    }

    /// 用识别正文保留原始空格和标点。对不齐的片段交回普通分句，避免漏字。
    private static func match(words: [TranscriptSegment], to text: String) -> [TranscriptSegment]? {
        var cursor = text.startIndex
        var matched: [TranscriptSegment] = []
        for var word in words {
            let token = word.text.filter { !$0.isWhitespace }
            guard !token.isEmpty else { continue }
            guard word.end >= word.start,
                  matched.last.map({ $0.start <= word.start && $0.end <= word.end }) ?? true else { return nil }
            let start = cursor
            for character in token {
                while cursor < text.endIndex && text[cursor].isWhitespace { text.formIndex(after: &cursor) }
                guard cursor < text.endIndex, text[cursor] == character else { return nil }
                text.formIndex(after: &cursor)
            }
            word.text = String(text[start..<cursor])
            matched.append(word)
        }
        guard let first = matched.first, let last = matched.last, text[cursor...].allSatisfy(\.isWhitespace),
              last.end > first.start else { return nil }
        matched[matched.count - 1].text += text[cursor...]
        return matched
    }

    private static func splitWords(_ words: [TranscriptSegment]) -> [TranscriptSegment] {
        guard let firstWord = words.first, let lastWord = words.last else { return [] }
        let text = words.map(\.text).joined()
        let wordBreaks = Set(SubtitleText.breakPoints(in: text))
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let sentenceBreaks = Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).map { range in
            text[range].lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? range.upperBound
        })
        var positions = [text.startIndex]
        var widths = [0.0]
        for word in words {
            guard let position = text.index(positions.last!, offsetBy: word.text.count, limitedBy: text.endIndex) else {
                return split(TranscriptSegment(start: firstWord.start, end: lastWord.end, text: text))
            }
            positions.append(position)
            // 拉丁字符通常比汉字窄；真实画布宽度由渲染器决定。
            widths.append(word.text.reduce(widths.last!) { width, character in
                width + (character.isWhitespace ? 0.25 : character.isASCII ? 0.55 : 1)
            })
        }

        let limit = Double(maxCharacters)
        var candidates = [0]
        var result: [TranscriptSegment] = []
        for end in 1..<words.count {
            let previous = words[end - 1], following = words[end]
            guard previous.start < Time.min(previous.end, following.start), following.start < lastWord.end else { continue }
            let index = positions[end]
            let gap = following.start - previous.end
            guard wordBreaks.contains(index) || sentenceBreaks.contains(index) else { continue }
            candidates.append(end)
            if sentenceBreaks.contains(index) || gap >= speechPause {
                result += selectCues(candidates)
                candidates = [end]
            }
        }
        candidates.append(words.count)
        result += selectCues(candidates)
        return result

        func selectCues(_ boundaries: [Int]) -> [TranscriptSegment] {
            var costs = Array(repeating: Double.infinity, count: boundaries.count)
            var next = Array(repeating: boundaries.count - 1, count: boundaries.count)
            costs[costs.count - 1] = 0
            for i in boundaries.indices.dropLast().reversed() {
                let first = boundaries[i]
                for j in (i + 1)..<boundaries.count {
                    let last = boundaries[j]
                    let width = widths[last] - widths[first]
                    let duration = (words[last - 1].end - words[first].start).seconds
                    if j > i + 1, width > limit || duration > 6 { break }
                    let end = positions[last]
                    let lastCharacter = text[text.index(before: end)]
                    let gap = last < words.count ? max(0, (words[last].start - words[last - 1].end).seconds) : 0
                    let pauseBonus = j == boundaries.count - 1 ? 0 : min(5, gap * 18)
                    let punctuationBonus = j < boundaries.count - 1 && clauseSeparators.contains(lastCharacter) ? 4.0 : 0
                    let readingPenalty = max(0, width - max(0.8, duration) * 9)
                    let cost = 16 + max(0, limit / 3 - width) * 1.5 + max(0, 1 - duration) * 9
                        + readingPenalty - pauseBonus - punctuationBonus + costs[j]
                    if cost < costs[i] {
                        costs[i] = cost
                        next[i] = j
                    }
                }
            }
            var cues: [TranscriptSegment] = []
            var i = 0
            while i < boundaries.count - 1 {
                let first = boundaries[i], last = boundaries[next[i]]
                let start = words[first].start
                let end = last < words.count ? Time.min(words[last - 1].end, words[last].start) : words[last - 1].end
                let cue = text[positions[first]..<positions[last]].trimmingCharacters(in: edgePunctuation)
                if !cue.isEmpty, end > start { cues.append(TranscriptSegment(start: start, end: end, text: cue)) }
                i = next[i]
            }
            return cues
        }
    }

    /// 识别模型偶尔在一句话中间给出时间戳。仅拼接紧邻、能放进同一条字幕的两段话。
    static func split(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var pending: TranscriptSegment?
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            if let previous = pending {
                let gap = segment.start - previous.end
                let separator = needsWordSpace(previous.text.last, segment.text.first) ? " " : ""
                let joined = previous.text + separator + segment.text
                if gap >= .zero, gap <= maxRecognitionGap,
                   previous.text.last.map({ !sentenceEndings.contains($0) }) == true,
                   joined.trimmingCharacters(in: edgePunctuation).count <= characterLimit(for: joined),
                   sentences(in: joined).count == 1 {
                    pending = TranscriptSegment(start: previous.start, end: segment.end, text: joined)
                    continue
                }
                result.append(contentsOf: split(previous))
            }
            pending = segment
        }
        if let pending { result.append(contentsOf: split(pending)) }
        return result.sorted { $0.start < $1.start }
    }

    public static func split(_ segment: TranscriptSegment) -> [TranscriptSegment] {
        let pieces = sentences(in: segment.text)
            .flatMap { chunk($0.trimmingCharacters(in: edgePunctuation)) }
            .filter { !$0.isEmpty }
        guard !pieces.isEmpty else { return [] }

        let total = pieces.reduce(0) { $0 + $1.count }
        let span = segment.end - segment.start
        var result: [TranscriptSegment] = []
        var cursor = segment.start
        var used = 0
        for (i, piece) in pieces.enumerated() {
            used += piece.count
            let end = i == pieces.count - 1 ? segment.end : segment.start + span * (Double(used) / Double(total))
            result.append(TranscriptSegment(start: cursor, end: end, text: piece))
            cursor = end
        }
        return result
    }

    private static func sentences(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).map { String(text[$0]) }
    }

    private static func characterLimit(for text: String) -> Int {
        text.firstMatch(of: eastAsianText) == nil && text.firstMatch(of: latinWord) != nil ? maxLatinCharacters : maxCharacters
    }

    private static func needsWordSpace(_ left: Character?, _ right: Character?) -> Bool {
        guard let left, let right else { return false }
        return (left.isASCII && ",;:".contains(left) || String(left).wholeMatch(of: latinWord) != nil)
            && String(right).wholeMatch(of: latinWord) != nil
    }

    /// 长句优先在逗号等自然停顿处切开，其次按长度和词边界分段。
    private static func chunk(_ s: String) -> [String] {
        let count = s.count
        let maxCharacters = characterLimit(for: s)
        guard count > maxCharacters else { return [s] }
        let parts = Int((Double(count) / Double(maxCharacters)).rounded(.up))
        let size = Int((Double(count) / Double(parts)).rounded(.up))
        var words = s.ranges(of: latinWord)
        if maxCharacters == Self.maxCharacters {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = s
            let eastAsianWords = tokenizer.tokens(for: s.startIndex..<s.endIndex).filter {
                let word = s[$0]
                return word.count <= maxCharacters && word.allSatisfy { String($0).wholeMatch(of: eastAsianText) != nil }
            }
            words.append(contentsOf: eastAsianWords)
            words.sort { $0.lowerBound < $1.lowerBound }
        }
        var wordIndex = 0
        var out: [String] = []
        var start = s.startIndex
        while start < s.endIndex {
            guard let limit = s.index(start, offsetBy: maxCharacters, limitedBy: s.endIndex), limit < s.endIndex else {
                out.append(s[start...].trimmingCharacters(in: edgePunctuation))
                break
            }
            var end = s.index(start, offsetBy: size)
            let earliestBreak = s.index(start, offsetBy: size / 2)
            if let punctuation = s[earliestBreak..<limit].indices.last(where: { index in
                clauseSeparators.contains(s[index]) && !(s[s.index(before: index)].isNumber && s[s.index(after: index)].isNumber)
            }) {
                end = s.index(after: punctuation)
            } else {
                while wordIndex < words.count && words[wordIndex].upperBound <= end {
                    wordIndex += 1
                }
                if wordIndex < words.count, words[wordIndex].lowerBound < end {
                    let word = words[wordIndex]
                    // 单词本身超过字数上限时，整词单独成句。
                    end = word.lowerBound == start || word.upperBound <= limit ? word.upperBound : word.lowerBound
                }
            }
            out.append(s[start..<end].trimmingCharacters(in: edgePunctuation))
            start = end
            while start < s.endIndex && s[start].isWhitespace {
                s.formIndex(after: &start)
            }
        }
        return out
    }
}
