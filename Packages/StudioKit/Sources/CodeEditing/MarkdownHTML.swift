import Foundation

/// Markdown as HTML, for showing a README the way GitHub does: Foundation's parser (CommonMark with GitHub's
/// tables and strikethrough) reads it, and its blocks and inline styles become tags. Images and links stay as
/// written; the viewer resolves them.
public enum MarkdownHTML {
    public static func body(_ markdown: String) -> String {
        guard let parsed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        ) else {
            return "<pre>" + escape(markdown) + "</pre>"
        }
        var html = ""
        // The blocks open around the previous run, outermost first.
        var open: [PresentationIntent.IntentType] = []
        for run in parsed.runs {
            let blocks = Array((run.presentationIntent?.components ?? []).reversed())
            var shared = 0
            while shared < open.count, shared < blocks.count, open[shared] == blocks[shared] { shared += 1 }
            for index in (shared..<open.count).reversed() { html += close(open[index], parent: index > 0 ? open[index - 1] : nil) }
            for (index, block) in blocks[shared...].enumerated() { html += opening(block, parent: shared + index > 0 ? blocks[shared + index - 1] : nil) }
            open = blocks
            let text = String(parsed[run.range].characters)
            if blocks.last.map({ if case .thematicBreak = $0.kind { true } else { false } }) == true { continue }
            html += inline(text, run: run)
        }
        for index in open.indices.reversed() { html += close(open[index], parent: index > 0 ? open[index - 1] : nil) }
        return html
    }

    /// A whole page: the body in GitHub-like styles for light and dark.
    public static func page(_ markdown: String, title: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>\(escape(title))</title><style>\(style)</style></head>
        <body><article>\(body(markdown))</article></body></html>
        """
    }

    private static func opening(_ block: PresentationIntent.IntentType, parent: PresentationIntent.IntentType?) -> String {
        switch block.kind {
        case .paragraph: return "<p>"
        case .header(let level): return "<h\(level)>"
        case .orderedList: return "<ol>"
        case .unorderedList: return "<ul>"
        case .listItem: return "<li>"
        case .codeBlock(let language):
            return language.map { "<pre><code class=\"language-\(escape($0))\">" } ?? "<pre><code>"
        case .blockQuote: return "<blockquote>"
        case .thematicBreak: return "<hr>"
        case .table: return "<table>"
        case .tableHeaderRow: return "<thead><tr>"
        case .tableRow: return "<tr>"
        case .tableCell:
            if let parent, case .tableHeaderRow = parent.kind { return "<th>" }
            return "<td>"
        @unknown default: return "<div>"
        }
    }

    private static func close(_ block: PresentationIntent.IntentType, parent: PresentationIntent.IntentType?) -> String {
        switch block.kind {
        case .paragraph: return "</p>\n"
        case .header(let level): return "</h\(level)>\n"
        case .orderedList: return "</ol>\n"
        case .unorderedList: return "</ul>\n"
        case .listItem: return "</li>\n"
        case .codeBlock: return "</code></pre>\n"
        case .blockQuote: return "</blockquote>\n"
        case .thematicBreak: return "\n"
        case .table: return "</table>\n"
        case .tableHeaderRow: return "</tr></thead>\n"
        case .tableRow: return "</tr>\n"
        case .tableCell:
            if let parent, case .tableHeaderRow = parent.kind { return "</th>" }
            return "</td>"
        @unknown default: return "</div>\n"
        }
    }

    private static func inline(_ text: String, run: AttributedString.Runs.Run) -> String {
        if let image = run.imageURL {
            return "<img src=\"\(escape(image.relativeString))\" alt=\"\(escape(text))\">"
        }
        let styles = run.inlinePresentationIntent ?? []
        // HTML written in the Markdown — a README's centred logo and title — shows as GitHub shows it, not as its source.
        if styles.contains(.inlineHTML) || styles.contains(.blockHTML) { return sanitized(text) }
        var html = escape(text)
        if styles.contains(.code) { html = "<code>\(html)</code>" }
        if styles.contains(.strikethrough) { html = "<del>\(html)</del>" }
        if styles.contains(.emphasized) { html = "<em>\(html)</em>" }
        if styles.contains(.stronglyEmphasized) { html = "<strong>\(html)</strong>" }
        if styles.contains(.lineBreak) { html += "<br>" }
        if let link = run.link { html = "<a href=\"\(escape(link.relativeString))\">\(html)</a>" }
        return html
    }

    /// The tags GitHub keeps in a README, and what they may carry; anything else — scripts, styles, frames, event
    /// handlers — stays as text.
    static let allowedTags: Set<String> = [
        "a", "b", "blockquote", "br", "center", "code", "dd", "del", "details", "div", "dl", "dt", "em", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "i", "img", "ins", "kbd", "li", "ol", "p", "picture", "pre", "s", "samp", "small", "span", "strike", "strong", "sub", "summary",
        "sup", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "tt", "u", "ul", "var",
    ]
    static let allowedAttributes: Set<String> = ["align", "alt", "colspan", "height", "href", "open", "rowspan", "src", "title", "valign", "width"]

    /// HTML from the Markdown with only those tags and attributes left; a link or an image keeps only an address
    /// that isn't a script.
    static func sanitized(_ html: String) -> String {
        let source = html.replacing(/<!--[\s\S]*?-->/, with: "")
        var out = ""
        var rest = source[...]
        while let match = rest.firstMatch(of: /<(\/?)([A-Za-z][A-Za-z0-9]*)((?:\s[^<>]*)?)\/?>/) {
            out += rest[..<match.range.lowerBound].replacing("<", with: "&lt;")
            let name = match.2.lowercased()
            if !allowedTags.contains(name) {
                out += escape(String(match.0))
            } else if match.1 == "/" {
                out += "</\(name)>"
            } else {
                var attributes: [(String, String)] = []
                for attribute in match.3.matches(of: /([A-Za-z][A-Za-z-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/) {
                    let key = attribute.1.lowercased()
                    guard allowedAttributes.contains(key), !attributes.contains(where: { $0.0 == key }) else { continue }
                    let value = String(attribute.2 ?? attribute.3 ?? attribute.4 ?? "").replacing("&amp;", with: "&")
                    if key == "href" || key == "src" {
                        let address = value.lowercased().filter { !$0.isWhitespace && !$0.isNewline }
                        if let colon = address.firstIndex(of: ":"), !["http", "https", "mailto"].contains(String(address[..<colon])),
                           !address[..<colon].contains("/"), !address[..<colon].contains("#"), !address[..<colon].contains("?") { continue }
                    }
                    attributes.append((key, value))
                }
                // The address first: the viewer finds an image by `<img src="`.
                attributes.sort { ($0.0 == "src" ? 0 : 1) < ($1.0 == "src" ? 0 : 1) }
                out += "<\(name)" + attributes.map { " \($0.0)=\"\(escape($0.1))\"" }.joined() + ">"
            }
            rest = rest[match.range.upperBound...]
        }
        return out + rest.replacing("<", with: "&lt;")
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(character)
            }
        }
        return out
    }

    static let style = """
    :root { color-scheme: light dark; --fg: #1f2328; --muted: #59636e; --line: #d1d9e0; --soft: #f6f8fa; --link: #0969da; }
    @media (prefers-color-scheme: dark) { :root { --fg: #d1d7e0; --muted: #9198a1; --line: #3d444d; --soft: #212830; --link: #4493f8; } }
    html { background: transparent; }
    body { margin: 0; font: 15px/1.6 -apple-system, "SF Pro Text", sans-serif; color: var(--fg); }
    article { max-width: 860px; margin: 0 auto; padding: 24px 32px 64px; }
    h1, h2 { padding-bottom: .3em; border-bottom: 1px solid var(--line); }
    h1, h2, h3, h4, h5, h6 { margin: 24px 0 16px; line-height: 1.25; font-weight: 600; }
    h1 { font-size: 2em; } h2 { font-size: 1.5em; } h3 { font-size: 1.25em; }
    p, ul, ol, blockquote, pre, table { margin: 0 0 16px; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    code { font: 85% "SF Mono", ui-monospace, Menlo, monospace; background: var(--soft); padding: .2em .4em; border-radius: 6px; }
    pre { background: var(--soft); padding: 16px; border-radius: 6px; overflow: auto; line-height: 1.45; }
    pre code { background: none; padding: 0; font-size: 85%; }
    blockquote { padding: 0 1em; color: var(--muted); border-left: .25em solid var(--line); margin-left: 0; }
    ul, ol { padding-left: 2em; } li + li { margin-top: .25em; } li > p { margin: 0; }
    table { border-collapse: collapse; display: block; overflow: auto; }
    th, td { padding: 6px 13px; border: 1px solid var(--line); } th { font-weight: 600; } tr:nth-child(2n) td { background: var(--soft); }
    hr { height: .25em; border: 0; background: var(--line); margin: 24px 0; }
    img { max-width: 100%; }
    .diagram { margin: 0 0 16px; padding: 12px; background: #fff; border-radius: 6px; overflow: auto; }
    .diagram svg { max-width: 100%; height: auto; }
    """
}
