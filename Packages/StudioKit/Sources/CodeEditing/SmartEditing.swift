import Foundation

enum SmartEditing {
    static func occurrences(_ text: NSString, selections: [NSRange], all: Bool) -> [NSRange] {
        guard let first = selections.first, first.length > 0 else { return selections }
        let needle = text.substring(with: first)
        var result = all ? [] : selections
        let start = all ? 0 : selections.last!.upperBound
        for span in [NSRange(location: start, length: text.length - start), NSRange(location: 0, length: start)] {
            var search = span
            while search.length > 0 {
                let hit = text.range(of: needle, options: .literal, range: search)
                guard hit.location != NSNotFound else { break }
                if all || !selections.contains(where: { NSIntersectionRange($0, hit).length > 0 }) {
                    result.append(hit)
                    if !all { return result }
                }
                search = NSRange(location: hit.upperBound, length: search.upperBound - hit.upperBound)
            }
        }
        return result
    }

    static func expanded(_ text: NSString, _ selection: NSRange) -> NSRange {
        var best = NSRange(location: 0, length: text.length)
        func consider(_ start: Int, _ end: Int) {
            if start <= selection.location, end >= selection.upperBound,
               end - start > selection.length, end - start < best.length {
                best = NSRange(location: start, length: end - start)
            }
        }
        let line = text.lineRange(for: selection)
        consider(line.location, line.upperBound)
        // Bound synchronous work even in generated or minified files.
        let start = max(0, selection.location - 65_536)
        var stack: [(UInt16, Int)] = []
        var quote: UInt16?, escaped = false
        for i in start..<min(text.length, selection.upperBound + 65_536) {
            let c = text.character(at: i)
            if let q = quote {
                if !escaped && (c == q || c == 10) { quote = nil }
                escaped = c == 92 && !escaped
            } else if c == 34 || c == 39 { quote = c }
            else if c == 40 || c == 91 || c == 123 { stack.append((c == 40 ? 41 : c + 2, i)) }
            else if let last = stack.last, c == last.0 {
                stack.removeLast()
                consider(last.1 + 1, i)
                consider(last.1, i + 1)
            }
        }
        return best
    }

    static func functionMove(_ text: NSString, at selection: NSRange, up: Bool) -> LineCommand.Edit? {
        guard text.length <= 1_000_000 else { return nil }
        let pattern = #"(?m)^([ \t]*)(?:(?:private|public|protected|internal|open|static|final|override|async|export|class|mutating|nonisolated)\s+)*(?:func|fun|def|function|fn|funcs)\s+\w+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let hits = regex.matches(in: text as String, range: NSRange(location: 0, length: text.length))
        guard let index = hits.lastIndex(where: { $0.range.location <= selection.location }) else { return nil }
        let other = index + (up ? -1 : 1)
        guard hits.indices.contains(other), hits[index].range(at: 1).length == hits[other].range(at: 1).length else { return nil }
        func body(_ i: Int) -> NSRange {
            let hit = hits[i], start = hit.range.location
            var end = text.lineRange(for: hit.range).upperBound
            var last = end
            while end < text.length {
                let line = text.lineRange(for: NSRange(location: end, length: 0))
                let string = text.substring(with: line)
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let indent = string.prefix { $0 == " " || $0 == "\t" }.count
                    if indent <= hit.range(at: 1).length {
                        if indent == hit.range(at: 1).length && trimmed == "}" { last = line.upperBound }
                        break
                    }
                    last = line.upperBound
                }
                end = line.upperBound
            }
            while last > start && [10, 13].contains(text.character(at: last - 1)) { last -= 1 }
            return NSRange(location: start, length: last - start)
        }
        let a = body(min(index, other)), b = body(max(index, other))
        guard a.upperBound <= b.location, selection.upperBound <= (up ? b : a).upperBound else { return nil }
        let gap = text.substring(with: NSRange(location: a.upperBound, length: b.location - a.upperBound))
        guard gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return .init(range: NSUnionRange(a, b), replacement: text.substring(with: b) + gap + text.substring(with: a),
                     selection: NSRange(location: selection.location + (up ? a.location - b.location : b.upperBound - a.upperBound),
                                        length: selection.length))
    }

    static func edit(_ action: EditorAction, text: NSString, selection: NSRange, ext: String, paste: String? = nil) -> LineCommand.Edit? {
        let line = text.lineRange(for: selection)
        let original = text.substring(with: line)
        let eol = original.contains("\r\n") ? "\r\n" : "\n"
        let indent = String(original.prefix { $0 == " " || $0 == "\t" })
        var range = selection
        var replacement: String
        switch action {
        case .moveScopeUp, .moveScopeDown: return functionMove(text, at: selection, up: action == .moveScopeUp)
        case .join:
            var end = line.upperBound
            if text.lineRange(for: NSRange(location: line.location, length: 0)) == line {
                guard end < text.length else { return nil }
                end = text.lineRange(for: NSRange(location: end, length: 0)).upperBound
            }
            while end > line.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
            range = NSRange(location: line.location, length: end - line.location)
            replacement = text.substring(with: range).replacingOccurrences(of: #"[ \t]*\r?\n[ \t]*"#, with: " ", options: .regularExpression)
        case .blockComment:
            if range.length == 0 { range = line }
            let source = text.substring(with: range)
            let (left, right): (String, String)
            switch ext {
            case "html", "xml", "vue", "md", "svg": (left, right) = ("<!--", "-->")
            case "swift","js","ts","jsx","tsx","java","c","cpp","h","cs","kt","go","rs","css","php","dart","sql","m","mm","scala": (left, right) = ("/*", "*/")
            default: return nil
            }
            if source.hasPrefix(left), source.hasSuffix(right), source.count >= left.count + right.count {
                replacement = String(source.dropFirst(left.count).dropLast(right.count))
            } else {
                guard !source.contains(right) else { return nil }
                replacement = left + source + right
            }
            return .init(range: range, replacement: replacement, selection: .init(location: range.location, length: replacement.utf16.count))
        case .smartPaste:
            guard let paste else { return nil }
            let lines = paste.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            let shared = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
            replacement = lines.enumerated().map { i, value in
                (i > 0 && !value.isEmpty ? indent : "") + value.dropFirst(shared)
            }.joined(separator: eol)
        case .finish:
            let body = original.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.contains("//"), !body.contains("/*") else { return nil }
            var closing: [Character] = [], quote: Character?, escaped = false
            for c in body {
                if let q = quote {
                    if c == q && !escaped { quote = nil }
                    escaped = c == "\\" && !escaped
                } else if c == "\"" || c == "'" { quote = c }
                else if c == "(" { closing.append(")") }
                else if c == "[" { closing.append("]") }
                else if c == closing.last { closing.removeLast() }
            }
            guard quote == nil else { return nil }
            replacement = String(closing.reversed())
            if ["java","c","cpp","js","ts","cs","php","dart"].contains(ext), !body.isEmpty,
               ![";", "{", "}", ":"].contains(body.last!) { replacement += ";" }
            var end = line.upperBound
            while end > line.location && [10, 13].contains(text.character(at: end - 1)) { end -= 1 }
            range = NSRange(location: end, length: 0)
            replacement += eol + indent
        default: return nil
        }
        return .init(range: range, replacement: replacement, selection: .init(location: range.location + replacement.utf16.count, length: 0))
    }
}
