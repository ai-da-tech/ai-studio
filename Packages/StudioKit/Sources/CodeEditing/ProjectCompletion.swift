import Foundation

public enum ProjectCompletion: Hashable, Sendable {
    case directory(String)
    case environment
    case classes

    static func context(_ line: String, extension ext: String) -> (source: Self, prefix: String)? {
        let quoted = line.lastIndex { $0 == "\"" || $0 == "'" || $0 == "`" }
        if let quoted {
            let value = String(line[line.index(after: quoted)...])
            let head = line[..<quoted].trimmingCharacters(in: .whitespaces)
            if head.hasSuffix("class=") || head.hasSuffix("className=") {
                return (.classes, String(value.reversed().prefix { !$0.isWhitespace }.reversed()))
            }
            if head.hasSuffix("getenv(") || head.hasSuffix("environ[") || head.hasSuffix("env[") || head.hasSuffix("environ.get(") {
                return (.environment, value)
            }
            if value.hasPrefix("./") || value.hasPrefix("../") || head.hasSuffix("from") || head.hasSuffix("import") || head.hasSuffix("require(") || head.hasSuffix("src=") || head.hasSuffix("href=") {
                guard !value.contains(":"), !value.hasPrefix("/"), !value.contains("\\") else { return nil }
                let folder = value.lastIndex(of: "/").map { String(value[...$0]) } ?? ""
                return (.directory(folder), String(value.dropFirst(folder.count)))
            }
        }
        let name = String(line.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }.reversed())
        let head = line.dropLast(name.count)
        if head.hasSuffix("process.env.") || head.hasSuffix("import.meta.env.") ||
            (["sh", "bash", "zsh", "env"].contains(ext) && (head.hasSuffix("$") || head.hasSuffix("${"))) {
            return (.environment, name)
        }
        return nil
    }

    static func closingTag(before: String, after: String, extension ext: String) -> String? {
        guard ["html", "htm", "vue", "svelte", "jsx", "tsx"].contains(ext),
              let opening = before.lastIndex(of: "<") else { return nil }
        let content = before[before.index(after: opening)...]
        guard let first = content.first, first.isLetter, !content.contains(">"), !content.hasSuffix("/"),
              content.filter({ $0 == "\"" }).count.isMultiple(of: 2), content.filter({ $0 == "'" }).count.isMultiple(of: 2) else { return nil }
        let tag = String(content.prefix { $0.isLetter || $0.isNumber || "-_:.".contains($0) })
        guard tag.count == content.count || content.dropFirst(tag.count).first?.isWhitespace == true else { return nil }
        let void = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]
        guard !void.contains(tag.lowercased()), !after.hasPrefix("</" + tag + ">") else { return nil }
        if ["jsx", "tsx"].contains(ext), opening != before.startIndex {
            let previous = before[..<opening].trimmingCharacters(in: .whitespaces)
            if previous.last?.isLetter == true && !previous.hasSuffix("return") { return nil }
        }
        return "</" + tag + ">"
    }

    func items(_ names: [String], prefix: String) -> [EditorCompletion] {
        let kind: Int
        switch self {
        case .directory: kind = 17
        case .environment: kind = 6
        case .classes: kind = 7
        }
        return names.lazy.filter { $0 != prefix && $0.lowercased().hasPrefix(prefix.lowercased()) }.prefix(200).map {
            var entry = EditorCompletion(label: $0, detail: nil, documentation: nil, insert: $0, kind: $0.hasSuffix("/") ? 19 : kind)
            entry.origin = .project
            return entry
        }
    }
}
