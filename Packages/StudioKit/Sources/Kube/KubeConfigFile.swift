import Foundation

/// Kubeconfig files read and written by AI Studio itself, as kubectl reads them: YAML or JSON, several files in
/// KUBECONFIG merged — the first file with a cluster, user or context of a name wins it, and the first that names a
/// current context sets it — and paths to certificate and token files taken from the file's own folder. No
/// kubectl is needed on the Mac.
public enum KubeConfigFile {
    public typealias Object = [String: Any]

    /// The kubeconfig files kubectl would read: `path` (colon-separated), else KUBECONFIG, else ~/.kube/config.
    public static func paths(_ path: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        let given = path?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? environment["KUBECONFIG"]?.nilIfEmpty
        let list = given.map { $0.split(separator: ":").map { ($0 as NSString).expandingTildeInPath } }
            ?? [FileManager.default.homeDirectoryForCurrentUser.appending(path: ".kube/config").path(percentEncoded: false)]
        return list.filter { !$0.isEmpty }
    }

    /// The files merged as kubectl merges them; files that don't exist are passed over, as kubectl does.
    public static func load(_ paths: [String]) throws -> Object {
        var files: [Object] = []
        for path in paths where FileManager.default.fileExists(atPath: path) {
            guard let data = FileManager.default.contents(atPath: path) else { throw KubeConfig.Failure(message: "\(path) can't be read.") }
            do {
                files.append(resolvingPaths(try parse(String(decoding: data, as: UTF8.self)), from: (path as NSString).deletingLastPathComponent))
            } catch let error as KubeConfig.Failure {
                throw KubeConfig.Failure(message: "\(path): \(error.message)")
            }
        }
        return merge(files)
    }

    /// One file's text, YAML or JSON.
    public static func parse(_ text: String) throws -> Object {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        if trimmed.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? Object else {
                throw KubeConfig.Failure(message: "That isn't a kubeconfig.")
            }
            return object
        }
        var reader = YAMLReader(text)
        guard let object = try reader.read() as? Object else { throw KubeConfig.Failure(message: "That isn't a kubeconfig.") }
        return object
    }

    /// kubectl's merge: by name, the first file winning each entry; the first current context.
    public static func merge(_ files: [Object]) -> Object {
        var merged: Object = ["apiVersion": "v1", "kind": "Config", "preferences": Object()]
        for key in ["clusters", "users", "contexts"] {
            var seen = Set<String>()
            var entries: [Object] = []
            for file in files {
                for entry in file[key] as? [Object] ?? [] {
                    guard let name = entry["name"] as? String, seen.insert(name).inserted else { continue }
                    entries.append(entry)
                }
            }
            merged[key] = entries
        }
        if let current = files.lazy.compactMap({ ($0["current-context"] as? String)?.nilIfEmpty }).first { merged["current-context"] = current }
        return merged
    }

    static let pathFields: [String: [String]] = [
        "cluster": ["certificate-authority"],
        "user": ["client-certificate", "client-key", "tokenFile"],
    ]

    /// Relative paths made absolute against the file's folder, as kubectl resolves them.
    static func resolvingPaths(_ file: Object, from folder: String) -> Object {
        var file = file
        for (list, inner) in [("clusters", "cluster"), ("users", "user")] {
            file[list] = (file[list] as? [Object])?.map { entry in
                var entry = entry
                guard var body = entry[inner] as? Object else { return entry }
                for field in pathFields[inner] ?? [] {
                    if let path = body[field] as? String, !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") {
                        body[field] = (folder as NSString).appendingPathComponent(path)
                    }
                }
                entry[inner] = body
                return entry
            }
        }
        return file
    }

    /// Certificates and keys given as files put into the file as their `-data`, as `kubectl config view --flatten`
    /// does, so the file stands on its own.
    public static func flattened(_ file: Object) -> Object {
        var file = file
        for (list, inner) in [("clusters", "cluster"), ("users", "user")] {
            file[list] = (file[list] as? [Object])?.map { entry in
                var entry = entry
                guard var body = entry[inner] as? Object else { return entry }
                for field in ["certificate-authority", "client-certificate", "client-key"] {
                    guard let path = body[field] as? String,
                          let data = FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath) else { continue }
                    body[field + "-data"] = data.base64EncodedString()
                    body[field] = nil
                }
                entry[inner] = body
                return entry
            }
        }
        return file
    }

    /// The file as YAML, keys in kubectl's order at the top and sorted below.
    public static func yaml(_ file: Object) -> String {
        YAMLWriter.write(file, order: ["apiVersion", "clusters", "contexts", "current-context", "kind", "preferences", "users"])
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - YAML

/// The YAML kubeconfigs are written in: block mappings and sequences (a sequence may sit at its key's indent),
/// plain, single- and double-quoted scalars, `|` and `>` blocks, empty `{}` and `[]`, flow lists of scalars, and
/// comments. Anchors, tags and multi-line flow collections, which kubeconfigs don't use, aren't read.
struct YAMLReader {
    struct Line {
        let indent: Int
        let text: String
        let number: Int
    }

    private var lines: [Line] = []
    private var raw: [String]
    private var index = 0

    init(_ text: String) {
        raw = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (number, line) in raw.enumerated() {
            let content = Self.withoutComment(line)
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." { continue }
            let indent = content.prefix { $0 == " " }.count
            lines.append(Line(indent: indent, text: String(content.dropFirst(indent)).trimmingCharacters(in: .whitespaces), number: number))
        }
    }

    /// The line without a comment: `#` at its start or after a space, outside quotes.
    static func withoutComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for (offset, character) in line.enumerated() {
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                if previous == " " || previous == ":" || previous == "-" || previous == "[" || previous == "," || offset == 0 { quote = character }
            } else if character == "#", previous == " " || previous == "\t" || offset == 0 {
                return String(line.prefix(offset))
            }
            previous = character
        }
        return line
    }

    mutating func read() throws -> Any {
        guard !lines.isEmpty else { return [String: Any]() }
        return try block()
    }

    private func fail(_ message: String) -> KubeConfig.Failure {
        let line = index < lines.count ? lines[index].number + 1 : raw.count
        return KubeConfig.Failure(message: "YAML on line \(line): \(message)")
    }

    private static func isItem(_ text: String) -> Bool { text == "-" || text.hasPrefix("- ") }

    private mutating func block() throws -> Any {
        let line = lines[index]
        if Self.isItem(line.text) { return try sequence(line.indent) }
        if Self.split(line.text) != nil { return try mapping(line.indent) }
        index += 1
        return try Self.scalar(line.text)
    }

    private mutating func sequence(_ indent: Int) throws -> [Any] {
        var items: [Any] = []
        while index < lines.count, lines[index].indent == indent, Self.isItem(lines[index].text) {
            let line = lines[index]
            let rest = String(line.text.dropFirst()).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                index += 1
                items.append(index < lines.count && lines[index].indent > indent ? try block() : NSNull())
            } else {
                // `- key: value` opens a mapping whose keys line up with `key`.
                let offset = line.text.count - String(line.text.dropFirst()).drop { $0 == " " }.count
                lines[index] = Line(indent: indent + offset, text: rest, number: line.number)
                if Self.split(rest) != nil || Self.isItem(rest) {
                    items.append(try block())
                } else {
                    index += 1
                    items.append(try Self.scalar(rest))
                }
            }
        }
        return items
    }

    private mutating func mapping(_ indent: Int) throws -> [String: Any] {
        var object: [String: Any] = [:]
        while index < lines.count, lines[index].indent == indent, !Self.isItem(lines[index].text) {
            guard let (key, value) = Self.split(lines[index].text) else { throw fail("expected key: value") }
            let line = lines[index]
            index += 1
            if value.isEmpty {
                if index < lines.count, lines[index].indent > indent {
                    object[key] = try block()
                } else if index < lines.count, lines[index].indent == indent, Self.isItem(lines[index].text) {
                    object[key] = try sequence(indent)
                } else {
                    object[key] = NSNull()
                }
            } else if value.first == "|" || value.first == ">" {
                object[key] = literal(after: line, folded: value.first == ">", keep: value.contains("+"), strip: value.contains("-"))
            } else {
                object[key] = try Self.scalar(value)
            }
        }
        if index < lines.count, lines[index].indent > indent { throw fail("unexpected indentation") }
        return object
    }

    /// A `|` or `>` block: the raw lines deeper than its key.
    private mutating func literal(after key: Line, folded: Bool, keep: Bool, strip: Bool) -> String {
        var body: [String] = []
        var number = key.number + 1
        var indent: Int?
        while number < raw.count {
            let text = raw[number]
            let spaces = text.prefix { $0 == " " }.count
            if text.trimmingCharacters(in: .whitespaces).isEmpty {
                body.append("")
            } else if spaces > key.indent {
                indent = indent ?? spaces
                body.append(String(text.dropFirst(min(spaces, indent!))))
            } else {
                break
            }
            number += 1
        }
        while index < lines.count, lines[index].number < number { index += 1 }
        if !keep { while body.last == "" { body.removeLast() } }
        let text = folded ? body.joined(separator: " ") : body.joined(separator: "\n")
        return strip || body.isEmpty ? text : text + "\n"
    }

    /// `key: value` or `key:`, the key plain or quoted.
    static func split(_ text: String) -> (String, String)? {
        if let open = text.first, open == "\"" || open == "'" {
            guard let close = text.dropFirst().firstIndex(of: open) else { return nil }
            let after = text[text.index(after: close)...]
            guard after.hasPrefix(":"), after.count == 1 || after.dropFirst().first == " " else { return nil }
            let key = (try? scalar(String(text[...close]))) as? String ?? ""
            return (key, String(after.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        var search = text.startIndex
        while let colon = text[search...].firstIndex(of: ":") {
            let next = text.index(after: colon)
            if next == text.endIndex || text[next] == " " {
                let key = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, !key.hasPrefix("{"), !key.hasPrefix("[") else { return nil }
                return (key, String(text[next...]).trimmingCharacters(in: .whitespaces))
            }
            search = next
        }
        return nil
    }

    static func scalar(_ text: String) throws -> Any {
        switch text {
        case "~", "null", "Null", "NULL": return NSNull()
        case "true", "True", "TRUE": return true
        case "false", "False", "FALSE": return false
        case "{}": return [String: Any]()
        case "[]": return [Any]()
        default: break
        }
        if text.hasPrefix("\"") {
            guard text.count >= 2, text.hasSuffix("\""),
                  let value = try? JSONSerialization.jsonObject(with: Data("[\(text)]".utf8)) as? [String], let string = value.first
            else { throw KubeConfig.Failure(message: "A quoted value isn't closed: \(text.prefix(40))") }
            return string
        }
        if text.hasPrefix("'") {
            guard text.count >= 2, text.hasSuffix("'") else { throw KubeConfig.Failure(message: "A quoted value isn't closed: \(text.prefix(40))") }
            return String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if text.hasPrefix("["), text.hasSuffix("]") {
            return try text.dropFirst().dropLast().split(separator: ",").map { try scalar($0.trimmingCharacters(in: .whitespaces)) }
        }
        if let number = Int(text) { return number }
        return text
    }
}

/// YAML for a kubeconfig: block style, strings quoted where YAML would read them otherwise.
enum YAMLWriter {
    static func write(_ object: [String: Any], order: [String]) -> String {
        var out = ""
        mapping(object, indent: 0, order: order, into: &out)
        return out
    }

    private static func keys(_ object: [String: Any], order: [String]) -> [String] {
        object.keys.sorted { a, b in
            let x = order.firstIndex(of: a) ?? Int.max, y = order.firstIndex(of: b) ?? Int.max
            return x != y ? x < y : a < b
        }
    }

    private static func mapping(_ object: [String: Any], indent: Int, order: [String] = ["name"], into out: inout String) {
        for key in keys(object, order: order) {
            let pad = String(repeating: " ", count: indent)
            switch object[key] {
            case let child as [String: Any] where !child.isEmpty:
                out += "\(pad)\(text(key)):\n"
                mapping(child, indent: indent + 2, into: &out)
            case let list as [Any] where !list.isEmpty:
                out += "\(pad)\(text(key)):\n"
                sequence(list, indent: indent, into: &out)
            default:
                out += "\(pad)\(text(key)): \(scalar(object[key]))\n"
            }
        }
    }

    private static func sequence(_ list: [Any], indent: Int, into out: inout String) {
        let pad = String(repeating: " ", count: indent)
        for item in list {
            switch item {
            case let child as [String: Any] where !child.isEmpty:
                var body = ""
                mapping(child, indent: indent + 2, order: ["name"], into: &body)
                out += pad + "- " + body.dropFirst(indent + 2)
            case let inner as [Any] where !inner.isEmpty:
                out += "\(pad)-\n"
                sequence(inner, indent: indent + 2, into: &out)
            default:
                out += "\(pad)- \(scalar(item))\n"
            }
        }
    }

    private static func scalar(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull: return "null"
        case let flag as Bool: return flag ? "true" : "false"
        case let number as Int: return String(number)
        case let number as Double: return String(number)
        case is [String: Any]: return "{}"
        case is [Any]: return "[]"
        case let string as String: return text(string)
        default: return text("\(value!)")
        }
    }

    /// A string plain where YAML reads it back the same, else in double quotes.
    static func text(_ string: String) -> String {
        let special = ["true", "false", "null", "~", "yes", "no", "on", "off", ""]
        let plain = !special.contains(string.lowercased()) && Int(string) == nil && Double(string) == nil
            && !string.hasPrefix(" ") && !string.hasSuffix(" ")
            && !string.contains(": ") && !string.contains(" #") && !string.hasSuffix(":")
            && !string.contains(where: { $0.isNewline || $0 == "\t" || $0 == "\"" })
            && !"-?:,[]{}#&*!|>'%@`".contains(string.first!)
        if plain { return string }
        let data = (try? JSONSerialization.data(withJSONObject: [string], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }
}
