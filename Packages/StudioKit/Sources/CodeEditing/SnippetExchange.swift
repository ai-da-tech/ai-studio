import Foundation

extension UserSnippet {
    public static var examples: [UserSnippet] {
        [
            UserSnippet(trigger: "log", title: "console.log", extensions: "js, jsx, ts, tsx, vue", body: "console.log(${1:value});$0"),
            UserSnippet(trigger: "fn", title: "func", extensions: "swift", body: "func ${1:name}(${2:parameters}) {\n    $0\n}"),
            UserSnippet(trigger: "guardlet", title: "guard let", extensions: "swift", body: "guard let ${1:value} else { return }\n$0"),
            UserSnippet(trigger: "defn", title: "def", extensions: "py", body: "def ${1:name}(${2:args}):\n    $0"),
            UserSnippet(trigger: "iferr", title: "if err", extensions: "go", body: "if err != nil {\n    return ${1:err}\n}\n$0"),
            UserSnippet(trigger: "fn", title: "fn", extensions: "rs", body: "fn ${1:name}(${2:args}) {\n    $0\n}"),
            UserSnippet(trigger: "sel", title: "SELECT", extensions: "sql", body: "SELECT ${1:*} FROM ${2:table_name} WHERE ${3:condition};$0")
        ]
    }

    private static let languages = [
        "javascript": "js", "typescript": "ts", "javascriptreact": "jsx", "typescriptreact": "tsx",
        "python": "py", "rust": "rs", "ruby": "rb", "csharp": "cs", "shellscript": "sh",
        "markdown": "md", "kotlin": "kt", "yaml": "yaml", "objective-c": "m"
    ]

    private struct Entry: Decodable {
        let prefix: [String]
        let body: String
        let scope: String?
        let description: String?
        enum CodingKeys: CodingKey { case prefix, body, scope, description }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func strings(_ key: CodingKeys) throws -> [String] {
                if let string = try? c.decode(String.self, forKey: key) { return [string] }
                return try c.decode([String].self, forKey: key)
            }
            prefix = try strings(.prefix)
            body = try strings(.body).joined(separator: "\n")
            scope = try c.decodeIfPresent(String.self, forKey: .scope)
            description = try c.decodeIfPresent(String.self, forKey: .description)
        }
    }

    public static func importVSCode(_ data: Data, language: String? = nil) throws -> [UserSnippet] {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let entries = try decoder.decode([String: Entry].self, from: data)
        return entries.keys.sorted().flatMap { key -> [UserSnippet] in
            guard let entry = entries[key] else { return [] }
            let scope = (entry.scope ?? language ?? "").lowercased().split { $0 == "," || $0.isWhitespace }
                .map { languages[String($0)] ?? String($0) }.joined(separator: ", ")
            return entry.prefix.map { UserSnippet(trigger: $0, title: entry.description ?? key, extensions: scope, body: entry.body) }
        }
    }

    public static func exportVSCode(_ items: [UserSnippet]) throws -> Data {
        var entries: [String: [String: String]] = [:]
        for item in items {
            let title = item.title.isEmpty ? item.trigger : item.title
            var key = title
            var n = 1
            while entries[key] != nil { n += 1; key = title + " (\(n))" }
            var value = ["prefix": item.trigger, "body": item.body, "description": item.title]
            if !item.suffixes.isEmpty {
                value["scope"] = item.suffixes.sorted().map { ext in
                    languages.first { $0.value == ext }?.key ?? ext
                }.joined(separator: ",")
            }
            entries[key] = value
        }
        return try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys])
    }
}
