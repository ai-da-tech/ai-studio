import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import Foundation
import SwiftTreeSitter

/// What a stretch of code is, for its colour.
public enum SyntaxKind: Sendable, Hashable {
    case keyword, comment, string, number, type, variable, attribute
}

/// A coloured stretch of one line: UTF-16 offsets within the line.
public struct SyntaxRun: Sendable, Hashable {
    public let range: Range<Int>
    public let kind: SyntaxKind
}

/// Highlights whole files outside the editor, as for a diff: tree-sitter parses the text with the language the
/// editor would pick, and its highlight query names each stretch.
public enum SyntaxHighlighter {
    /// The runs of each line, one array per line; empty arrays for a language without a grammar here.
    public static func lines(of text: String, url: URL, limit: Int = 2_000_000) -> [[SyntaxRun]] {
        let starts = lineStarts(text)
        var result = Array(repeating: [SyntaxRun](), count: starts.count)
        guard text.utf16.count <= limit else { return result }
        let language = EditorLanguages.detect(url: url, text: text)
        let highlights: [(range: NSRange, name: String)]
        if url.pathExtension.lowercased() == "vue" {
            highlights = VueSyntax.highlights(in: text).map { ($0.range, $0.capture) }
        } else {
            guard let grammar = language.language, let query = TreeSitterModel.shared.query(for: language.id) else { return result }
            let parser = Parser()
            guard (try? parser.setLanguage(grammar)) != nil, let tree = parser.parse(text) else { return result }
            highlights = query.execute(in: tree).resolve(with: .init(string: text)).highlights().map { ($0.range, $0.name) }
        }
        for highlight in highlights {
            guard let kind = kind(of: highlight.name) else { continue }
            var location = highlight.range.location
            let end = highlight.range.location + highlight.range.length
            // A stretch across lines, such as a block comment, colours each line's part.
            while location < end {
                let line = lineIndex(of: location, in: starts)
                let lineEnd = line + 1 < starts.count ? starts[line + 1] - 1 : text.utf16.count
                let stop = min(end, max(lineEnd, location + 1))
                if stop > location {
                    result[line].append(SyntaxRun(range: (location - starts[line])..<(stop - starts[line]), kind: kind))
                }
                location = line + 1 < starts.count ? starts[line + 1] : end
            }
        }
        // Later, more specific captures win where they overlap earlier ones.
        return result
    }

    static func kind(of capture: String) -> SyntaxKind? {
        switch CaptureName.fromString(capture) {
        case .include, .constructor, .keyword, .boolean, .variableBuiltin, .keywordReturn, .keywordFunction, .repeat, .conditional, .tag: .keyword
        case .comment: .comment
        case .string: .string
        case .number, .float: .number
        case .type, .typeAlternate: .type
        case .variable, .property, .parameter: .variable
        case .function, .method: nil
        case nil: capture.hasPrefix("attribute") ? .attribute : nil
        }
    }

    private static func lineStarts(_ text: String) -> [Int] {
        var starts = [0]
        var offset = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 10 { starts.append(offset) }
        }
        return starts
    }

    private static func lineIndex(of offset: Int, in starts: [Int]) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }
}

extension JetBrainsTheme {
    /// The theme's colour for a kind of code.
    public static func color(for kind: SyntaxKind?, dark: Bool) -> NSColor {
        let theme = dark ? Self.dark : Self.light
        return switch kind {
        case .keyword: theme.keywords.color
        case .comment: theme.comments.color
        case .string: theme.strings.color
        case .number: theme.numbers.color
        case .type: theme.types.color
        case .variable: theme.variables.color
        case .attribute: theme.attributes.color
        case nil: theme.text.color
        }
    }

    /// The same colour, following the appearance by itself: for text painted once and shown in either.
    public static func color(for kind: SyntaxKind?) -> NSColor {
        NSColor(name: nil) { appearance in
            color(for: kind, dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        }
    }
}
