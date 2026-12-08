import Foundation

extension MCPTool {
    /// The tool's name on its server, as the server calls it.
    public var nameOnServer: String { toolName }

    /// The argument a query goes in, when this tool runs a query: one required string named `sql` or `query`,
    /// such as MCP Toolbox's `execute_sql` or ClickHouse's `run_select_query`. Nil for any other tool.
    public var queryArgument: String? {
        guard let schema = spec.inputSchema.objectValue,
              let properties = schema["properties"]?.objectValue,
              let required = schema["required"]?.arrayValue?.compactMap(\.stringValue),
              required.count == 1, let name = required.first, ["sql", "query"].contains(name),
              properties[name]?.objectValue?["type"]?.stringValue == "string",
              // A search's query is words, not a statement: atlassian-mcp's confluence_search isn't a database.
              name == "sql" || !nameOnServer.lowercased().contains("search")
        else { return nil }
        return name
    }
}

/// A query's rows as a table, read from what a database's MCP tool answered: one JSON object a line (MCP
/// Toolbox gives a content part per row), or one JSON array of objects. Columns keep the order the server wrote
/// them in, which is the query's.
public struct QueryTable: Equatable, Sendable {
    public var columns: [String]
    /// A cell per column; nil is SQL's NULL or a column the row lacks.
    public var rows: [[String?]]

    public init(columns: [String], rows: [[String?]]) {
        self.columns = columns
        self.rows = rows
    }

    /// Nil when the text isn't rows: a message, an error, or nothing.
    public static func parse(_ text: String) -> QueryTable? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var objects: [[(String, String?)]] = []
        if trimmed.hasPrefix("[") {
            var scanner = OrderedJSON(trimmed)
            guard let items = scanner.array(), scanner.atEnd else { return nil }
            objects = items
        } else {
            for line in trimmed.split(separator: "\n", omittingEmptySubsequences: true) {
                var scanner = OrderedJSON(String(line))
                guard let object = scanner.object(), scanner.atEnd else { return nil }
                objects.append(object)
            }
        }
        guard !objects.isEmpty else { return nil }
        var columns: [String] = []
        for object in objects {
            for (key, _) in object where !columns.contains(key) { columns.append(key) }
        }
        let rows = objects.map { object in
            let cells = Dictionary(object, uniquingKeysWith: { first, _ in first })
            return columns.map { cells[$0] ?? nil }
        }
        return QueryTable(columns: columns, rows: rows)
    }
}

/// Whether a statement only reads, by its first word: anything else may change the database, and the console
/// asks before running it.
public enum SQLStatement {
    public static func onlyReads(_ sql: String) -> Bool {
        var text = Substring(sql)
        // Leading space and comments.
        while true {
            text = text.drop(while: { $0.isWhitespace })
            if text.hasPrefix("--") {
                text = text.drop(while: { $0 != "\n" })
            } else if text.hasPrefix("/*"), let end = text.range(of: "*/") {
                text = text[end.upperBound...]
            } else {
                break
            }
        }
        let word = text.prefix(while: { $0.isLetter }).lowercased()
        guard ["select", "with", "show", "explain", "describe", "desc", "values", "table"].contains(word) else { return false }
        // A WITH can end in an INSERT, UPDATE or DELETE; so can EXPLAIN ANALYZE run one.
        if word == "with" || word == "explain" {
            let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
            return words.isDisjoint(with: ["insert", "update", "delete", "merge", "drop", "alter", "truncate", "create"])
        }
        return true
    }
}

/// A small JSON reader that keeps an object's keys in order, which JSONSerialization doesn't. Values come back
/// as text to show: a string as itself, null as nil, anything else as written.
struct OrderedJSON {
    private let bytes: [UInt8]
    private var index = 0

    init(_ text: String) { bytes = Array(text.utf8) }

    var atEnd: Bool {
        mutating get { skipSpace(); return index == bytes.count }
    }

    mutating func array() -> [[(String, String?)]]? {
        skipSpace()
        guard take(UInt8(ascii: "[")) else { return nil }
        var items: [[(String, String?)]] = []
        skipSpace()
        if take(UInt8(ascii: "]")) { return items }
        while true {
            guard let object = object() else { return nil }
            items.append(object)
            skipSpace()
            if take(UInt8(ascii: "]")) { return items }
            guard take(UInt8(ascii: ",")) else { return nil }
        }
    }

    /// An array's items as written, any kind.
    mutating func rawArray() -> [String]? {
        skipSpace()
        guard take(UInt8(ascii: "[")) else { return nil }
        var items: [String] = []
        skipSpace()
        if take(UInt8(ascii: "]")) { return items }
        while true {
            skipSpace()
            let start = index
            guard skipValue() else { return nil }
            items.append(String(decoding: bytes[start..<index], as: UTF8.self))
            skipSpace()
            if take(UInt8(ascii: "]")) { return items }
            guard take(UInt8(ascii: ",")) else { return nil }
        }
    }

    mutating func object() -> [(String, String?)]? {
        skipSpace()
        guard take(UInt8(ascii: "{")) else { return nil }
        var fields: [(String, String?)] = []
        skipSpace()
        if take(UInt8(ascii: "}")) { return fields }
        while true {
            skipSpace()
            guard let key = string() else { return nil }
            skipSpace()
            guard take(UInt8(ascii: ":")) else { return nil }
            skipSpace()
            if peek == UInt8(ascii: "\"") {
                guard let value = string() else { return nil }
                fields.append((key, value))
            } else {
                let start = index
                guard skipValue() else { return nil }
                let raw = String(decoding: bytes[start..<index], as: UTF8.self)
                fields.append((key, raw == "null" ? nil : raw))
            }
            skipSpace()
            if take(UInt8(ascii: "}")) { return fields }
            guard take(UInt8(ascii: ",")) else { return nil }
        }
    }

    private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        index += 1
        return true
    }

    private mutating func skipSpace() {
        while let byte = peek, byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { index += 1 }
    }

    /// A string, its escapes read by JSONDecoder.
    private mutating func string() -> String? {
        let start = index
        guard skipString() else { return nil }
        return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
    }

    private mutating func skipString() -> Bool {
        guard take(UInt8(ascii: "\"")) else { return false }
        while let byte = peek {
            index += 1
            if byte == UInt8(ascii: "\\") {
                index += 1
            } else if byte == UInt8(ascii: "\"") {
                return true
            }
        }
        return false
    }

    /// Any value, nested ones included.
    private mutating func skipValue() -> Bool {
        skipSpace()
        guard let byte = peek else { return false }
        switch byte {
        case UInt8(ascii: "\""):
            return skipString()
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            while let current = peek {
                if current == UInt8(ascii: "\"") {
                    guard skipString() else { return false }
                    continue
                }
                index += 1
                if current == UInt8(ascii: "{") || current == UInt8(ascii: "[") { depth += 1 }
                if current == UInt8(ascii: "}") || current == UInt8(ascii: "]") {
                    depth -= 1
                    if depth == 0 { return true }
                }
            }
            return false
        default:
            let start = index
            while let current = peek, !",}] \n\r\t".utf8.contains(current) { index += 1 }
            return index > start
        }
    }
}
