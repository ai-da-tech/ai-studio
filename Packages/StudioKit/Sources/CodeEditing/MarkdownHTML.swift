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
        var html = escape(text)
        let styles = run.inlinePresentationIntent ?? []
        if styles.contains(.code) { html = "<code>\(html)</code>" }
        if styles.contains(.strikethrough) { html = "<del>\(html)</del>" }
        if styles.contains(.emphasized) { html = "<em>\(html)</em>" }
        if styles.contains(.stronglyEmphasized) { html = "<strong>\(html)</strong>" }
        if styles.contains(.lineBreak) { html += "<br>" }
        if let link = run.link { html = "<a href=\"\(escape(link.relativeString))\">\(html)</a>" }
        return html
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
