import Foundation

/// Markdown split into the blocks a native view draws: headings, paragraphs, list items, code, tables, quotes and
/// rules — what trackers and agents write in a task's description. Inline marks (bold, code, links) stay in the
/// text for the view to draw.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// `marker` is `•` or `3.`; `level` counts the nesting, two spaces a level.
    case item(marker: String, level: Int, text: String)
    case code(language: String, text: String)
    case table(header: [String], rows: [[String]])
    case quote(String)
    case rule

    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                index += 1
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(language: language, text: code.joined(separator: "\n")))
            } else if let heading = trimmed.firstMatch(of: /^(#{1,6})\s+(.*?)\s*#*$/) {
                flush()
                blocks.append(.heading(level: heading.1.count, text: String(heading.2)))
                index += 1
            } else if trimmed.firstMatch(of: /^([-*_])(\s*\1){2,}$/) != nil {
                flush()
                blocks.append(.rule)
                index += 1
            } else if trimmed.hasPrefix("|"), index + 1 < lines.count, isDivider(lines[index + 1]) {
                flush()
                let header = cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    var row = cells(lines[index].trimmingCharacters(in: .whitespaces))
                    // Rows as wide as the header: short ones filled, long ones cut.
                    row = Array((row + Array(repeating: "", count: max(0, header.count - row.count))).prefix(header.count))
                    rows.append(row)
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
            } else if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quoted.append(String(lines[index].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
            } else if let item = line.firstMatch(of: /^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$/) {
                flush()
                let marker = String(item.2)
                let level = item.1.replacingOccurrences(of: "\t", with: "  ").count / 2
                blocks.append(.item(marker: "-*+".contains(marker) ? "•" : marker.replacingOccurrences(of: ")", with: "."),
                                    level: level, text: String(item.3)))
                index += 1
            } else {
                // A line under a list item, indented, carries on its text.
                if paragraph.isEmpty, line.first == " ", case .item(let marker, let level, let text)? = blocks.last {
                    blocks[blocks.count - 1] = .item(marker: marker, level: level, text: text + "\n" + trimmed)
                } else {
                    paragraph.append(trimmed)
                }
                index += 1
            }
        }
        flush()
        return blocks
    }

    /// `| --- | :---: |`: the line under a table's header.
    private static func isDivider(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.hasPrefix("-") else { return false }
        return trimmed.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ row: String) -> [String] {
        var row = Substring(row)
        if row.hasPrefix("|") { row = row.dropFirst() }
        if row.hasSuffix("|") { row = row.dropLast() }
        return row.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
