import AppKit
import CodeEditLanguages
@preconcurrency import CodeEditSourceEditor
import CodeEditTextView
import Foundation
import SwiftTreeSitter
import TreeSitterVue

/// A Vue single-file component's colours: tree-sitter-vue for the template's tags, attributes and directives, and
/// CodeEdit's own TypeScript, JavaScript and CSS for what sits inside — `<script>` (by its `lang`), `<style>`,
/// `{{ }}` and directive values.
public enum VueSyntax {
    static let language = Language(language: tree_sitter_vue())

    /// The template's own parts, named as CodeEdit's themes colour them.
    static let highlights = """
    (tag_name) @tag
    (end_tag (tag_name) @tag)
    (comment) @comment
    (attribute_name) @property
    (attribute (quoted_attribute_value) @string)
    (attribute (attribute_value) @string)
    (directive_name) @keyword
    (directive_attribute ":" @keyword)
    (directive_attribute "@" @keyword)
    (directive_attribute "#" @keyword)
    (directive_value) @property
    (directive_modifier) @method
    (dynamic_directive_inner_value) @variable
    (interpolation "{{" @keyword)
    (interpolation "}}" @keyword)
    (doctype) @keyword
    """

    /// What holds code of another language.
    static let embedded = """
    (script_element (start_tag) @start (raw_text) @script)
    (style_element (raw_text) @style)
    (interpolation (raw_text) @expression)
    (directive_attribute (quoted_attribute_value (attribute_value) @expression))
    """

    static let highlightQuery = try? Query(language: language, data: Data(highlights.utf8))
    static let embeddedQuery = try? Query(language: language, data: Data(embedded.utf8))

    /// Every coloured stretch of the text, as UTF-16 ranges and CodeEdit's capture names; code inside a block is
    /// its own language's, in place of the template's.
    public static func highlights(in text: String) -> [(range: NSRange, capture: String)] {
        let parser = Parser()
        guard (try? parser.setLanguage(language)) != nil, let tree = parser.parse(text),
              let highlightQuery, let embeddedQuery else { return [] }
        let source = text as NSString
        var blocks: [(range: NSRange, language: CodeLanguage)] = []
        for match in embeddedQuery.execute(in: tree) {
            let start = match.captures.first { $0.name == "start" }
            for capture in match.captures where capture.name != "start" {
                let language: CodeLanguage
                switch capture.name {
                case "style": language = .css
                case "script":
                    let tag = start.map { source.substring(with: $0.range) } ?? ""
                    let lang = tag.firstMatch(of: /lang\s*=\s*["']?([a-z]+)/)?.1 ?? "js"
                    language = switch lang { case "ts": .typescript; case "tsx": .tsx; case "jsx": .jsx; default: .javascript }
                default: language = .typescript
                }
                blocks.append((capture.range, language))
            }
        }
        var found: [(range: NSRange, capture: String)] = []
        for highlight in highlightQuery.execute(in: tree).resolve(with: .init(string: text)).highlights() {
            if blocks.contains(where: { NSIntersectionRange($0.range, highlight.range).length > 0 }) { continue }
            found.append((highlight.range, highlight.name))
        }
        for block in blocks where block.range.length > 0 {
            guard let grammar = block.language.language, let query = TreeSitterModel.shared.query(for: block.language.id) else { continue }
            let inner = Parser()
            let code = source.substring(with: block.range)
            guard (try? inner.setLanguage(grammar)) != nil, let innerTree = inner.parse(code) else { continue }
            for highlight in query.execute(in: innerTree).resolve(with: .init(string: code)).highlights() {
                found.append((NSRange(location: highlight.range.location + block.range.location, length: highlight.range.length), highlight.name))
            }
        }
        return found
    }
}

/// The editor's highlighter for `.vue` files: everything is worked out again after each edit, as components are
/// small, and asked-for ranges are answered from that.
@MainActor
final class VueHighlightProvider: HighlightProviding {
    private var ranges: [HighlightRange] = []

    func setUp(textView: TextView, codeLanguage: CodeLanguage) {
        update(textView.string)
    }

    func applyEdit(textView: TextView, range: NSRange, delta: Int, completion: @escaping @MainActor (Result<IndexSet, any Error>) -> Void) {
        update(textView.string)
        completion(.success(IndexSet(integersIn: 0..<max(textView.string.utf16.count, 1))))
    }

    func queryHighlightsFor(textView: TextView, range: NSRange, completion: @escaping @MainActor (Result<[HighlightRange], any Error>) -> Void) {
        completion(.success(ranges.compactMap { highlight in
            let shared = NSIntersectionRange(highlight.range, range)
            return shared.length > 0 ? HighlightRange(range: shared, capture: highlight.capture) : nil
        }))
    }

    private func update(_ text: String) {
        ranges = VueSyntax.highlights(in: text).compactMap { found in
            CaptureName.fromString(found.capture).map { HighlightRange(range: found.range, capture: $0) }
        }
    }
}
