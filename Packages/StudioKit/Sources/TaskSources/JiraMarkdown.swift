import Foundation

/// Markdown and Atlassian's document format (ADF), both ways, for what AI Studio writes to Jira and reads back:
/// headings, bullet and numbered lists, code blocks, quotes, rules, and bold, italic, strikethrough, code and links
/// inside lines. What it doesn't know stays text.
enum JiraMarkdown {
    // MARK: Markdown → ADF

    static func document(_ markdown: String) -> [String: Any] {
        ["type": "doc", "version": 1, "content": blocks(markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))]
    }

    private static func blocks(_ lines: [String]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var paragraph: [String] = []
        var index = 0
        func flush() {
            if !paragraph.isEmpty { result.append(["type": "paragraph", "content": inlineLines(paragraph)]) }
            paragraph = []
        }
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                index += 1
            } else if trimmed.hasPrefix("```") {
                flush()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                var block: [String: Any] = ["type": "codeBlock"]
                if !language.isEmpty { block["attrs"] = ["language": language] }
                let text = code.joined(separator: "\n")
                if !text.isEmpty { block["content"] = [["type": "text", "text": text]] }
                result.append(block)
            } else if let (level, title) = heading(trimmed) {
                flush()
                result.append(["type": "heading", "attrs": ["level": level], "content": inline(title)])
                index += 1
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                result.append(["type": "rule"])
                index += 1
            } else if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    let inner = lines[index].trimmingCharacters(in: .whitespaces).dropFirst()
                    quoted.append(String(inner.hasPrefix(" ") ? inner.dropFirst() : inner))
                    index += 1
                }
                // A quote holds paragraphs, lists and code only: a heading in it goes as bold text, a rule is dropped.
                let inner = quotable(blocks(quoted))
                if !inner.isEmpty { result.append(["type": "blockquote", "content": inner]) }
            } else if listMarker(line) != nil {
                flush()
                let (list, next) = self.list(lines, from: index)
                result.append(list)
                index = next
            } else {
                paragraph.append(line)
                index += 1
            }
        }
        flush()
        return result
    }

    /// What a quote may hold: a heading turns into a bold paragraph, a quote inside it into its own blocks, rules go.
    private static func quotable(_ blocks: [[String: Any]]) -> [[String: Any]] {
        blocks.flatMap { block -> [[String: Any]] in
            switch block["type"] as? String {
            case "heading": [["type": "paragraph", "content": (block["content"] as? [[String: Any]] ?? []).map(bold)]]
            case "blockquote": quotable(block["content"] as? [[String: Any]] ?? [])
            case "rule": []
            default: [block]
            }
        }
    }

    private static func bold(_ node: [String: Any]) -> [String: Any] {
        var node = node
        let marks = node["marks"] as? [[String: Any]] ?? []
        guard node["type"] as? String == "text", !marks.contains(where: { ["code", "strong"].contains($0["type"] as? String) }) else { return node }
        node["marks"] = marks + [["type": "strong"]]
        return node
    }

    /// `- `, `* `, `+ ` or `1. ` / `1) `: whether it's numbered, how far it's indented, and the text after it.
    private static func listMarker(_ line: String) -> (ordered: Bool, indent: Int, text: String)? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.count
        let rest = line.dropFirst(indent)
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            return (false, indent, String(rest.dropFirst(2)))
        }
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count < 10 {
            let after = rest.dropFirst(digits.count)
            if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " {
                return (true, indent, String(after.dropFirst(2)))
            }
        }
        return nil
    }

    /// A list and the lists nested in it, deeper-indented items going into the item above them.
    private static func list(_ lines: [String], from start: Int) -> ([String: Any], Int) {
        guard let first = listMarker(lines[start]) else { return ([:], start + 1) }
        var items: [[String: Any]] = []
        var index = start
        while index < lines.count, let marker = listMarker(lines[index]), marker.indent == first.indent, marker.ordered == first.ordered {
            var content: [[String: Any]] = [["type": "paragraph", "content": inline(marker.text)]]
            index += 1
            // Lines carrying on the item's text, and lists nested under it.
            while index < lines.count {
                let line = lines[index]
                if line.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if let nested = listMarker(line) {
                    guard nested.indent > first.indent else { break }
                    let (sublist, next) = list(lines, from: index)
                    content.append(sublist)
                    index = next
                } else if line.prefix(while: { $0 == " " }).count > first.indent {
                    var paragraph = content[content.count - 1]
                    if paragraph["type"] as? String == "paragraph" {
                        paragraph["content"] = (paragraph["content"] as? [[String: Any]] ?? []) + [["type": "hardBreak"]]
                            + inline(line.trimmingCharacters(in: .whitespaces))
                        content[content.count - 1] = paragraph
                    }
                    index += 1
                } else {
                    break
                }
            }
            items.append(["type": "listItem", "content": content])
        }
        return (["type": first.ordered ? "orderedList" : "bulletList", "content": items], index)
    }

    private static func heading(_ line: String) -> (Int, String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return (hashes, String(line.dropFirst(hashes + 1)).trimmingCharacters(in: .whitespaces))
    }

    private static func inlineLines(_ lines: [String]) -> [[String: Any]] {
        var content: [[String: Any]] = []
        for (index, line) in lines.enumerated() {
            if index > 0 { content.append(["type": "hardBreak"]) }
            content += inline(line.trimmingCharacters(in: .whitespaces))
        }
        return content
    }

    /// Text with its marks: `code`, [links](url), **bold**, *italic* or _italic_, ~~struck~~; marks nest.
    static func inline(_ text: String, marks: [[String: Any]] = []) -> [[String: Any]] {
        var nodes: [[String: Any]] = []
        var plain = ""
        func node(_ string: String, _ marks: [[String: Any]]) -> [String: Any] {
            var node: [String: Any] = ["type": "text", "text": string]
            if !marks.isEmpty { node["marks"] = marks }
            return node
        }
        func flush() {
            if !plain.isEmpty { nodes.append(node(plain, marks)) }
            plain = ""
        }
        var rest = Substring(text)
        while let character = rest.first {
            if character == "`", let end = rest.dropFirst().firstIndex(of: "`") {
                flush()
                let code = String(rest[rest.index(after: rest.startIndex)..<end])
                // Jira takes code with a link and nothing else: code inside bold text is refused as INVALID_INPUT.
                if !code.isEmpty { nodes.append(node(code, marks.filter { $0["type"] as? String == "link" } + [["type": "code"]])) }
                rest = rest[rest.index(after: end)...]
                continue
            }
            if character == "[", let close = rest.firstIndex(of: "]"), rest[rest.index(after: close)...].first == "(",
               let paren = rest[close...].firstIndex(of: ")") {
                let label = String(rest[rest.index(after: rest.startIndex)..<close])
                let href = String(rest[rest.index(close, offsetBy: 2)..<paren])
                if !label.isEmpty, !href.isEmpty, !href.contains(" ") {
                    flush()
                    nodes += inline(label, marks: marks + [["type": "link", "attrs": ["href": href]]])
                    rest = rest[rest.index(after: paren)...]
                    continue
                }
            }
            if let (delimiter, mark) = [("**", "strong"), ("__", "strong"), ("~~", "strike"), ("*", "em"), ("_", "em")]
                .first(where: { rest.hasPrefix($0.0) }) {
                let after = rest.dropFirst(delimiter.count)
                // Opening only before text, closing only after it: `2 * 3`, snake_case and lone stars stay as they are.
                let wordBefore = plain.last.map { $0.isLetter || $0.isNumber } ?? false
                if let first = after.first, !first.isWhitespace, !(delimiter.hasPrefix("_") && wordBefore),
                   let end = closing(delimiter, in: after) {
                    flush()
                    nodes += inline(String(after[after.startIndex..<end]), marks: marks + [["type": mark]])
                    rest = after[after.index(end, offsetBy: delimiter.count)...]
                    continue
                }
            }
            plain.append(character)
            rest = rest.dropFirst()
        }
        flush()
        return nodes
    }

    private static func closing(_ delimiter: String, in text: Substring) -> Substring.Index? {
        var search = text.index(after: text.startIndex)
        while search < text.endIndex, var range = text[search...].range(of: delimiter) {
            // In a run of the same mark (`***`) the closing one is its last: `**` closes `***both***` after `*`.
            while range.upperBound < text.endIndex, text[range.upperBound] == delimiter.first {
                range = text.index(after: range.lowerBound)..<text.index(after: range.upperBound)
            }
            let before = text[text.index(before: range.lowerBound)]
            let after = text[range.upperBound...].first
            let isWordAfter = after.map { $0.isLetter || $0.isNumber } ?? false
            // `**bold***` isn't a single star's closing; `_` closes only at a word's end.
            if !before.isWhitespace, !(delimiter.count == 1 && after == delimiter.first),
               !(delimiter.hasPrefix("_") && isWordAfter) {
                return range.lowerBound
            }
            search = range.upperBound
        }
        return nil
    }

    // MARK: ADF → Markdown

    /// Markdown out of an Atlassian document: blocks on lines of their own, lists marked, marks kept.
    static func markdown(_ node: Any?) -> String {
        if let text = node as? String { return text }
        return render(node, depth: 0)
    }

    private static func render(_ node: Any?, depth: Int) -> String {
        guard let node = node as? [String: Any] else { return "" }
        let children = node["content"] as? [Any] ?? []
        let attrs = node["attrs"] as? [String: Any]
        switch node["type"] as? String {
        // Blocks a blank line apart, as Markdown writes paragraphs.
        case "doc": return children.map { render($0, depth: depth) }.filter { !$0.isEmpty }.joined(separator: "\n")
        case "text": return marked(node)
        case "hardBreak": return "\n"
        case "paragraph": return inline(children) + "\n"
        case "heading":
            let level = max(1, min(6, attrs?["level"] as? Int ?? 1))
            return String(repeating: "#", count: level) + " " + inline(children) + "\n"
        case "codeBlock":
            let language = attrs?["language"] as? String ?? ""
            let code = children.map { render($0, depth: depth) }.joined()
            return "```\(language)\n\(code)\n```\n"
        case "blockquote":
            let inner = children.map { render($0, depth: depth) }.joined()
            return inner.split(separator: "\n", omittingEmptySubsequences: false).dropLast(inner.hasSuffix("\n") ? 1 : 0)
                .map { "> " + $0 }.joined(separator: "\n") + "\n"
        case "rule": return "---\n"
        case "bulletList", "orderedList":
            let ordered = node["type"] as? String == "orderedList"
            let start = attrs?["order"] as? Int ?? 1
            return children.enumerated().map { index, item in
                let marker = ordered ? "\(start + index). " : "- "
                return listItem(item, marker: marker, depth: depth)
            }.joined()
        case "listItem": return listItem(node, marker: "- ", depth: depth)
        case "mention": return (attrs?["text"] as? String) ?? ""
        case "emoji": return (attrs?["text"] as? String) ?? (attrs?["shortName"] as? String) ?? ""
        case "inlineCard", "blockCard": return (attrs?["url"] as? String).map { "<\($0)>" } ?? ""
        default: return children.map { render($0, depth: depth) }.joined()
        }
    }

    /// An item's first line after its marker, the rest — its nested lists too — indented under it.
    private static func listItem(_ item: Any, marker: String, depth: Int) -> String {
        let indent = String(repeating: "  ", count: depth)
        let children = (item as? [String: Any])?["content"] as? [Any] ?? []
        var text = ""
        for child in children {
            let type = (child as? [String: Any])?["type"] as? String
            if type == "bulletList" || type == "orderedList" {
                text += render(child, depth: depth + 1)
            } else {
                let lines = render(child, depth: depth).split(separator: "\n", omittingEmptySubsequences: false)
                for (index, line) in lines.enumerated() where !(index == lines.count - 1 && line.isEmpty) {
                    text += (text.isEmpty ? indent + marker : indent + String(repeating: " ", count: marker.count)) + line + "\n"
                }
            }
        }
        return text.isEmpty ? indent + marker + "\n" : text
    }

    /// A paragraph's text with its marks. Jira gives a mark to each piece of text, and a piece of code inside
    /// bold text comes without the bold, so marking each piece on its own wrote `**Not **`x`** or …**`: here a mark
    /// stays open across the pieces that share it and across code or a mention between them, and spaces stay
    /// outside its delimiters, as Markdown needs.
    private static func inline(_ nodes: [Any]) -> String {
        let delimiters = ["strike": "~~", "strong": "**", "em": "*"]
        let order = ["strike", "strong", "em"]
        var out = ""
        var open: [String] = []
        func emphasis(_ node: Any) -> Set<String>? {
            guard let node = node as? [String: Any], node["type"] as? String == "text", !(node["text"] as? String ?? "").isEmpty else { return nil }
            return Set((node["marks"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String }).intersection(order)
        }
        /// Whether the node only sits between marked text — code, a mention — and takes the marks around it.
        func isNeutral(_ node: Any) -> Bool {
            guard let node = node as? [String: Any] else { return false }
            switch node["type"] as? String {
            case "mention", "emoji": return true
            case "text": return (node["marks"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "code" }
            default: return false
            }
        }
        func move(to marks: Set<String>, before text: inout String) {
            let target = order.filter { marks.contains($0) }
            var kept = 0
            while kept < open.count, kept < target.count, open[kept] == target[kept] { kept += 1 }
            if open.count > kept {
                // Spaces before a closing delimiter would keep it from closing.
                let spaces = String(out.reversed().prefix { $0 == " " })
                out.removeLast(spaces.count)
                out += open[kept...].reversed().map { delimiters[$0]! }.joined() + spaces
                open.removeLast(open.count - kept)
            }
            if target.count > kept {
                let spaces = String(text.prefix { $0 == " " })
                text.removeFirst(spaces.count)
                out += spaces + target[kept...].map { delimiters[$0]! }.joined()
                open += target[kept...]
            }
        }
        for (index, node) in nodes.enumerated() {
            var marks: Set<String>
            if isNeutral(node) {
                // Kept open only if the text after it goes on with them.
                let next = nodes[(index + 1)...].first { !isNeutral($0) }.flatMap(emphasis) ?? []
                marks = Set(open).intersection(next)
            } else if let own = emphasis(node) {
                marks = own
            } else if (node as? [String: Any])?["type"] as? String == "text" {
                continue
            } else {
                marks = []
            }
            var text: String
            if let node = node as? [String: Any], node["type"] as? String == "text" {
                text = marked(node, emphasis: false)
            } else if let node = node as? [String: Any], node["type"] as? String == "mention" {
                // `@` and a mention of `@Name` showed as `@@Name`.
                let name = String(((node["attrs"] as? [String: Any])?["text"] as? String ?? "").drop { $0 == "@" })
                if out.hasSuffix("@") { out.removeLast() }
                text = name.isEmpty ? "" : "@" + name
            } else {
                text = render(node, depth: 0)
            }
            move(to: marks, before: &text)
            out += text
        }
        var nothing = ""
        move(to: [], before: &nothing)
        return out
    }

    private static func marked(_ node: [String: Any], emphasis: Bool = true) -> String {
        var text = node["text"] as? String ?? ""
        let marks = node["marks"] as? [[String: Any]] ?? []
        let types = marks.compactMap { $0["type"] as? String }
        if types.contains("code") { text = "`\(text)`" }
        if emphasis, types.contains("em") { text = "*\(text)*" }
        if emphasis, types.contains("strong") { text = "**\(text)**" }
        if emphasis, types.contains("strike") { text = "~~\(text)~~" }
        if let link = marks.first(where: { $0["type"] as? String == "link" }),
           let href = (link["attrs"] as? [String: Any])?["href"] as? String {
            text = text == href ? "<\(href)>" : "[\(text)](\(href))"
        }
        return text
    }
}
