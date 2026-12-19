import Foundation

/// VS Code's /pattern/format/options suffix, shared by variables and numbered fields.
struct SnippetTransform {
    var field: Int
    var range: NSRange
    let pattern: String
    let format: String
    let flags: String

    static func parse(_ characters: [Character], from start: Int, field: Int) -> (Self, Int)? {
        guard start < characters.count, characters[start] == "/" else { return nil }
        var index = start + 1
        func part(_ separator: Character, nested: Bool = false) -> String? {
            var result = ""
            var depth = 0
            while index < characters.count {
                let c = characters[index]
                index += 1
                if c == separator && depth == 0 { return result }
                if c == "\\", index < characters.count {
                    if characters[index] != "/" { result.append(c) }
                    result.append(characters[index])
                    index += 1
                    continue
                }
                if nested, c == "{" { depth += 1 }
                if nested, c == "}" { depth -= 1 }
                result.append(c)
            }
            return nil
        }
        guard let pattern = part("/"), let format = part("/", nested: true), let flags = part("}"),
              flags.allSatisfy({ "gimsuy".contains($0) }) else { return nil }
        return (Self(field: field, range: NSRange(), pattern: pattern, format: format, flags: flags), index)
    }

    func apply(_ value: String) -> String {
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        if flags.contains("s") { options.insert(.dotMatchesLineSeparators) }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return value }
        let source = value as NSString
        let full = NSRange(location: 0, length: source.length)
        let matches = flags.contains("g") ? expression.matches(in: value, range: full)
            : [expression.firstMatch(in: value, range: full)].compactMap { $0 }
        let output = NSMutableString(string: value)
        for match in matches.reversed() {
            let text = NSMutableString(string: format)
            let tokens = try? NSRegularExpression(pattern: #"\$(?:([0-9]+)|\{([0-9]+)(?::([^}]*))?\})"#)
            for token in (tokens?.matches(in: format, range: NSRange(location: 0, length: text.length)) ?? []).reversed() {
                let group = token.range(at: 1).location == NSNotFound ? 2 : 1
                guard let number = Int(text.substring(with: token.range(at: group))) else { continue }
                let capture = number < match.numberOfRanges ? match.range(at: number) : NSRange(location: NSNotFound, length: 0)
                let part = capture.location == NSNotFound ? "" : source.substring(with: capture)
                let spec = token.range(at: 3)
                let result = spec.location == NSNotFound ? part : Self.format(part, with: text.substring(with: spec))
                text.replaceCharacters(in: token.range, with: result)
            }
            output.replaceCharacters(in: match.range, with: text as String)
        }
        return output as String
    }

    private static func format(_ part: String, with spec: String) -> String {
        func capital(_ word: String) -> String { word.prefix(1).uppercased() + word.dropFirst() }
        switch spec {
        case "/upcase": return part.uppercased()
        case "/downcase": return part.lowercased()
        case "/capitalize": return capital(part)
        case "/camelcase", "/pascalcase":
            let words = part.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            return words.enumerated().map { index, word in
                index == 0 && spec == "/camelcase" ? word.prefix(1).lowercased() + word.dropFirst() : capital(word)
            }.joined()
        default:
            if spec.first == "+" { return part.isEmpty ? "" : String(spec.dropFirst()) }
            if spec.first == "?" {
                let branches = spec.dropFirst().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                return String(branches[part.isEmpty && branches.count == 2 ? 1 : 0])
            }
            return part.isEmpty ? (spec.first == "-" ? String(spec.dropFirst()) : spec) : ""
        }
    }
}
