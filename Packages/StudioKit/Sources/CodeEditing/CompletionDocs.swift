import Foundation

/// A completion's documentation as the list can show it: its first code block apart, to be drawn highlighted, and
/// the prose without Markdown's marks — `**`, backticks, `#`, links' addresses — which the list shows as they are.
public enum CompletionDocs {
    public static func split(_ markdown: String) -> (code: String?, text: String?) {
        var code: [String] = []
        var prose: [String] = []
        var inCode = false
        var tookCode = false
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode { tookCode = true }
                inCode.toggle()
                continue
            }
            if inCode {
                if tookCode { prose.append(line) } else { code.append(line) }
                continue
            }
            prose.append(plain(line))
        }
        let shownCode = code.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // Blank lines run together into one.
        var text = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        while text.contains("\n\n\n") { text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return (shownCode.isEmpty ? nil : shownCode, text.isEmpty ? nil : text)
    }

    /// A line of Markdown as text: headings' `#`, emphasis, inline code's backticks and links' addresses gone.
    static func plain(_ line: String) -> String {
        var line = line
        if let heading = line.firstMatch(of: /^\s*#{1,6}\s+(.*)$/) { line = String(heading.1) }
        line = line.replacing(/!?\[([^\]]*)\]\([^)]*\)/) { String($0.1) }
        line = line.replacing(/\*\*([^*]+)\*\*/) { String($0.1) }
        line = line.replacing(/__([^_]+)__/) { String($0.1) }
        line = line.replacing(/(^|[\s(])\*([^*\s][^*]*)\*(?=$|[\s.,;:)])/) { String($0.1) + String($0.2) }
        line = line.replacing(/`([^`]*)`/) { String($0.1) }
        if line.trimmingCharacters(in: .whitespaces).firstMatch(of: /^([-*_])(\s*\1){2,}$/) != nil { return "" }
        if let item = line.firstMatch(of: /^(\s*)[-*+]\s+(.*)$/) { line = String(item.1) + "• " + String(item.2) }
        return line
    }
}
