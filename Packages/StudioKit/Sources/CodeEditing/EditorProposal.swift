import Foundation
import FoundationModels

public struct EditorProposal: Sendable {
    public struct Block: Identifiable, Sendable {
        public let id: Int
        public let range: Range<Int>
        let lines: [String]
        public let original: String
        public let proposed: String
    }
    public let blocks: [Block]
    private let lines: [String]
    private let separator: String

    public init(original: String, proposed: String) {
        let eol = original.contains("\r\n") ? "\r\n" : "\n"
        separator = eol
        let old = original.components(separatedBy: eol)
        let new = proposed.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        lines = old
        func same(_ a: Int, _ b: Int) -> Bool {
            old.indices.contains(a) && new.indices.contains(b) && old[a].utf8.elementsEqual(new[b].utf8)
        }
        // Bound the lookahead for large replacements. Each unchanged line separates blocks.
        var result: [Block] = [], i = 0, j = 0
        while i < old.count || j < new.count {
            if same(i, j) { i += 1; j += 1; continue }
            let a = i, b = j
            repeat {
                if i == old.count { j = new.count; break }
                if j == new.count { i = old.count; break }
                if same(i + 1, j + 1) { i += 1; j += 1; break }
                if let step = (1...32).first(where: { same(i + $0, j) || same(i, j + $0) }) {
                    if same(i + step, j) { i += step } else { j += step }
                    break
                }
                i += 1
                j += 1
            } while !same(i, j)
            result.append(Block(id: result.count, range: a..<i, lines: Array(new[b..<j]),
                                original: old[a..<i].joined(separator: eol), proposed: new[b..<j].joined(separator: eol)))
        }
        blocks = result
    }
    public func applying(_ accepted: Set<Int>) -> String {
        var output = lines
        for block in blocks.reversed() where accepted.contains(block.id) {
            output.replaceSubrange(block.range, with: block.lines)
        }
        return output.joined(separator: separator)
    }
    /// Include the adjacent separator for a pure deletion or insertion, including at EOF.
    public func edit(for block: Block) -> (range: NSRange, text: String) {
        let start = block.range.lowerBound
        let before = lines.prefix(start).joined(separator: separator).utf16.count
        let gap = separator.utf16.count
        let atEnd = block.range.upperBound == lines.count
        if start > 0 && atEnd {
            let length = block.range.isEmpty ? 0 : block.original.utf16.count + gap
            return (NSRange(location: before, length: length), block.lines.isEmpty ? "" : separator + block.proposed)
        }
        let offset = before + (start == 0 ? 0 : gap)
        let length = block.original.utf16.count + (atEnd || block.range.isEmpty ? 0 : gap)
        return (NSRange(location: offset, length: length), block.proposed + (atEnd || block.lines.isEmpty ? "" : separator))
    }
    public static func local(instructions: String, prompt: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        return try await session.respond(to: prompt).content
    }

    /// Use the enclosing declaration for test drafting, otherwise just the clicked line.
    public static func scope(_ source: NSString, line: Int) -> NSRange {
        var index = 0
        for _ in 0..<max(0, line) {
            if index >= source.length { break }
            index = source.lineRange(for: .init(location: index, length: 0)).upperBound
        }
        let current = source.lineRange(for: .init(location: index, length: 0))
        var start = current.location
        while index - start < 30_000 {
            let header = source.lineRange(for: .init(location: start, length: 0))
            let title = source.substring(with: header)
            if title.range(of: #"\b(func|function|def|fn|fun)\s+\w+"#, options: .regularExpression) != nil {
                let indent = title.prefix { $0 == " " || $0 == "\t" }.count
                var end = header.upperBound
                while end < source.length && end - start < 30_000 {
                    let row = source.lineRange(for: .init(location: end, length: 0))
                    let text = source.substring(with: row)
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, text.prefix(while: { $0 == " " || $0 == "\t" }).count <= indent {
                        if trimmed == "}" { end = row.upperBound }
                        break
                    }
                    end = row.upperBound
                }
                if end > index { return .init(location: start, length: end - start) }
            }
            if start == 0 { break }
            start = source.lineRange(for: .init(location: start - 1, length: 1)).location
        }
        return current
    }
}
