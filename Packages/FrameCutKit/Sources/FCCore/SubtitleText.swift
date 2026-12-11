import Foundation
import NaturalLanguage

public enum SubtitleText {
    private static let joinedWord = #/[\p{Latin}\p{Nd}]+(?:['’\-‐‑.][\p{Latin}\p{Nd}]+)*/#
    private static let closing: Set<Character> = Set("，。！？；：、…,.!?;:)]}）】》〉」』”’")
    private static let opening: Set<Character> = Set("([{（【《〈「『“‘")

    /// 返回能保留词语完整、并把成对标点留在正确一侧的边界。
    public static func breakPoints(in text: String) -> [String.Index] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let protected = text.ranges(of: joinedWord)
        var points = Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).flatMap { [$0.lowerBound, $0.upperBound] })
        for index in text.indices where text[index].isWhitespace || closing.contains(text[index]) {
            points.insert(text.index(after: index))
        }
        var word = 0
        return points.sorted().filter { index in
            guard index > text.startIndex, index < text.endIndex else { return false }
            let right = text[index...].first { !$0.isWhitespace }
            let left = text[..<index].reversed().first { !$0.isWhitespace }
            guard let left, let right, !opening.contains(left), !closing.contains(right) else { return false }
            while word < protected.count && protected[word].upperBound <= index { word += 1 }
            return word == protected.count || index <= protected[word].lowerBound
        }
    }
}
