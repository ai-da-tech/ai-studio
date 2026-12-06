import AgentKit
import Foundation

/// A database the project reaches through one of its MCP servers — the connection its agents use too, so no
/// driver lives in AI Studio. Known by the server's tools: a SQL server has a query tool (see `queryArgument`),
/// MongoDB's own server has `find`, `list-databases` and `list-collections`.
public struct DatabaseServer: Sendable {
    public enum Kind: Sendable, Equatable { case sql, mongo }

    public let name: String
    public let kind: Kind
    private let tools: [String: MCPTool]

    /// The project's databases among its MCP servers' tools, in the servers' order.
    public static func all(in tools: [any AgentKit.Tool]) -> [DatabaseServer] {
        var order: [String] = []
        var byServer: [String: [String: MCPTool]] = [:]
        for tool in tools.compactMap({ $0 as? MCPTool }) {
            if byServer[tool.server] == nil { order.append(tool.server) }
            byServer[tool.server, default: [:]][tool.nameOnServer] = tool
        }
        return order.compactMap { server in
            let tools = byServer[server] ?? [:]
            if ["find", "list-databases", "list-collections"].allSatisfy({ tools[$0] != nil }) {
                return DatabaseServer(name: server, kind: .mongo, tools: tools)
            }
            if queryTool(among: tools.values) != nil {
                return DatabaseServer(name: server, kind: .sql, tools: tools)
            }
            return nil
        }
    }

    /// The tool that runs a query: of several (MCP Toolbox also takes one to plan), not one that explains it.
    private static func queryTool(among tools: some Collection<MCPTool>) -> MCPTool? {
        let candidates = tools.filter { $0.queryArgument != nil }.sorted { $0.nameOnServer < $1.nameOnServer }
        let explains = { (tool: MCPTool) in ["plan", "explain"].contains { tool.nameOnServer.lowercased().contains($0) } }
        return candidates.first { !explains($0) } ?? candidates.first
    }

    // MARK: SQL

    /// Runs a statement through the server's query tool.
    public func query(_ sql: String) async -> QueryOutcome {
        guard let tool = Self.queryTool(among: tools.values), let argument = tool.queryArgument else {
            return .failed("This server runs no queries.")
        }
        return await outcome { try await tool.call(.object([argument: .string(sql)])) }
    }

    /// The tables, when the server can list them (MCP Toolbox's servers can), with their schema when it isn't
    /// the default one.
    public func tables() async throws -> [String] {
        guard let list = tools["list_tables"] else { return [] }
        let properties = list.spec.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
        let result = try await list.call(properties["output_format"] != nil ? .object(["output_format": .string("simple")]) : .object([:]))
        if result.isError { throw DatabaseError(message: result.content) }
        guard let table = QueryTable.parse(result.content) else { return [] }
        let column = { (names: [String]) in names.lazy.compactMap { table.columns.firstIndex(of: $0) }.first }
        guard let name = column(["object_name", "table_name", "name"]) else { return [] }
        let schema = column(["schema_name", "table_schema", "schema"])
        return table.rows.compactMap { row in
            guard let table = row[name] else { return nil }
            if let schema, let owner = row[schema], !owner.isEmpty, owner != "public", owner != "dbo" { return "\(owner).\(table)" }
            return table
        }
    }

    // MARK: MongoDB

    public func databases() async throws -> [String] {
        try names(in: try await mongo("list-databases", [:]))
    }

    public func collections(in database: String) async throws -> [String] {
        let payload = try await mongo("list-collections", ["database": .string(database)])
        // The server wraps them as {"database": …, "collections": [{"name": …}]}.
        var scanner = OrderedJSON(payload)
        if let fields = scanner.object(), let list = fields.first(where: { $0.0 == "collections" })?.1 {
            return try names(in: list)
        }
        return try names(in: payload)
    }

    /// Documents matching `filter`, each as the server wrote it. Filter, sort and projection are written as in
    /// mongosh or as JSON; empty ones are left out.
    public func find(database: String, collection: String, filter: String, sort: String = "", projection: String = "", limit: Int) async -> QueryOutcome {
        do {
            var arguments: [String: JSONValue] = ["database": .string(database), "collection": .string(collection), "limit": .number(Double(limit))]
            for (name, text) in [("filter", filter), ("sort", sort), ("projection", projection)] {
                if let value = try MongoShellJSON.value(text) { arguments[name] = value }
            }
            return .documents(try documents(in: try await mongo("find", arguments)))
        } catch {
            return .failed((error as? DatabaseError)?.message ?? error.localizedDescription)
        }
    }

    public func aggregate(database: String, collection: String, pipeline: String) async -> QueryOutcome {
        do {
            guard let value = try MongoShellJSON.value(pipeline), value.arrayValue != nil else {
                return .failed("A pipeline is an array of stages: [{ $match: { … } }, …]")
            }
            let arguments: [String: JSONValue] = ["database": .string(database), "collection": .string(collection), "pipeline": value]
            return .documents(try documents(in: try await mongo("aggregate", arguments)))
        } catch {
            return .failed((error as? DatabaseError)?.message ?? error.localizedDescription)
        }
    }

    public func count(database: String, collection: String, filter: String) async throws -> Int? {
        guard let count = tools["count"] else { return nil }
        var arguments = try withConnection(["database": .string(database), "collection": .string(collection)], for: count)
        if let value = try MongoShellJSON.value(filter) { arguments["query"] = value }
        let result = try await count.call(.object(arguments))
        if result.isError { throw DatabaseError(message: result.content) }
        // "Found 2 documents in the collection …"
        return result.content.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) }
    }

    /// Calls one of MongoDB's tools and gives back the data in its answer, which the server fences off as
    /// untrusted between tags.
    private func mongo(_ name: String, _ arguments: [String: JSONValue]) async throws -> String {
        guard let tool = tools[name] else { throw DatabaseError(message: "The server has no \(name) tool.") }
        let result = try await tool.call(.object(try withConnection(arguments, for: tool)))
        if result.isError { throw DatabaseError(message: result.content) }
        return MongoAnswer.data(in: result.content) ?? ""
    }

    /// The server's tools take the connection they work on when it was started with a connection string:
    /// "preconfigured", as `list-connections` calls it.
    private func withConnection(_ arguments: [String: JSONValue], for tool: MCPTool) throws -> [String: JSONValue] {
        let required = tool.spec.inputSchema.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard required.contains("connectionId") else { return arguments }
        return arguments.merging(["connectionId": .string("preconfigured")]) { first, _ in first }
    }

    private func names(in payload: String) throws -> [String] {
        var scanner = OrderedJSON(payload)
        guard let items = scanner.array() else { return [] }
        return items.compactMap { item in item.first(where: { $0.0 == "name" })?.1 }
    }

    private func documents(in payload: String) throws -> [String] {
        guard !payload.isEmpty else { return [] }
        var scanner = OrderedJSON(payload)
        guard let items = scanner.rawArray() else { throw DatabaseError(message: payload) }
        return items
    }

    private func outcome(_ call: () async throws -> ToolResult) async -> QueryOutcome {
        do {
            let result = try await call()
            if result.isError { return .failed(result.content) }
            if result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .done }
            if let table = QueryTable.parse(result.content) { return .rows(table) }
            return .text(result.content)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public struct DatabaseError: Error, LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// What a query gave back.
public enum QueryOutcome: Sendable {
    case rows(QueryTable)
    /// MongoDB's documents, each as written.
    case documents([String])
    case done
    case text(String)
    case failed(String)
}

/// MongoDB's MCP server puts what it read between `<untrusted-user-data-…>` tags, after a note to the model.
enum MongoAnswer {
    /// The tags on lines of their own; the note before them names them too, within its sentence.
    static func data(in text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let open = lines.firstIndex(where: { $0.hasPrefix("<untrusted-user-data-") && $0.hasSuffix(">") }),
              let close = lines[(open + 1)...].firstIndex(where: { $0.hasPrefix("</untrusted-user-data-") })
        else { return nil }
        return lines[(open + 1)..<close].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// mongosh's way of writing a query — `{ status: 'new', total: { $gt: 5 } }` — made JSON: bare keys quoted,
/// single quotes made double. JSON itself passes as it is.
public enum MongoShellJSON {
    /// Nil for empty text.
    public static func value(_ text: String) throws -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let json = strict(trimmed)
        do {
            return try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        } catch {
            throw DatabaseError(message: String(localized: "Not a query: \(trimmed)"))
        }
    }

    static func strict(_ text: String) -> String {
        var out = ""
        let chars = Array(text)
        var index = 0
        // Trailing commas, as mongosh allows them.
        func dropTrailingComma() {
            if let last = out.lastIndex(where: { !$0.isWhitespace }), out[last] == "," { out.remove(at: last) }
        }
        while index < chars.count {
            let char = chars[index]
            if char == "\"" || char == "'" {
                // A string: copied with its escapes, made double-quoted.
                var body = ""
                index += 1
                while index < chars.count, chars[index] != char {
                    if chars[index] == "\\", index + 1 < chars.count {
                        body.append(chars[index]); body.append(chars[index + 1]); index += 2
                        continue
                    }
                    if char == "'", chars[index] == "\"" { body += "\\\"" } else { body.append(chars[index]) }
                    index += 1
                }
                index += 1
                out += "\"" + (char == "'" ? body.replacingOccurrences(of: "\\'", with: "'") : body) + "\""
            } else if char.isLetter || char == "$" || char == "_" {
                var word = ""
                while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "$" || chars[index] == "_" || chars[index] == "." {
                    word.append(chars[index]); index += 1
                }
                var look = index
                while look < chars.count, chars[look].isWhitespace { look += 1 }
                if word == "new" { continue }
                // ObjectId("…") and ISODate("…") as Extended JSON.
                if ["ObjectId", "ISODate", "Date"].contains(word), look < chars.count, chars[look] == "(",
                   let close = chars[look...].firstIndex(of: ")") {
                    let inside = String(chars[(look + 1)..<close]).trimmingCharacters(in: .whitespaces)
                    let literal = inside.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    out += word == "ObjectId" ? "{\"$oid\":\"\(literal)\"}" : "{\"$date\":\"\(literal)\"}"
                    index = close + 1
                    continue
                }
                let isKey = look < chars.count && chars[look] == ":"
                out += isKey || !["true", "false", "null"].contains(word) ? "\"\(word)\"" : word
            } else {
                if char == "}" || char == "]" { dropTrailingComma() }
                out.append(char)
                index += 1
            }
        }
        return out
    }
}

/// A MongoDB document for the eye: its fields in order, Extended JSON's wrappers (`$date`, `$oid`, …) shown as
/// their value, and the whole of it indented.
public struct MongoDocument: Sendable, Equatable {
    public let raw: String
    public let fields: [(name: String, value: String?)]

    public init(_ raw: String) {
        self.raw = raw
        var scanner = OrderedJSON(raw)
        fields = (scanner.object() ?? []).map { ($0.0, $0.1.map(Self.shown)) }
    }

    public static func == (lhs: MongoDocument, rhs: MongoDocument) -> Bool { lhs.raw == rhs.raw }

    /// A value as a cell shows it.
    static func shown(_ value: String) -> String {
        guard value.hasPrefix("{") else { return value }
        var scanner = OrderedJSON(value)
        if let fields = scanner.object(), fields.count == 1, let inner = fields[0].1,
           ["$oid", "$date", "$numberLong", "$numberDecimal", "$numberInt", "$numberDouble", "$uuid", "$symbol"].contains(fields[0].0) {
            return shown(inner)
        }
        return value
    }

    /// The columns of a set of documents: every field, in the order they first come.
    public static func columns(of documents: [MongoDocument]) -> [String] {
        var columns: [String] = []
        for document in documents {
            for field in document.fields where !columns.contains(field.name) { columns.append(field.name) }
        }
        return columns
    }

    /// The document indented two spaces a level, its keys kept in order.
    public var pretty: String {
        var out = ""
        var depth = 0
        var inString = false
        var escaped = false
        let pad = { (depth: Int) in "\n" + String(repeating: "  ", count: depth) }
        let chars = Array(raw)
        for (index, char) in chars.enumerated() {
            if inString {
                out.append(char)
                if escaped { escaped = false } else if char == "\\" { escaped = true } else if char == "\"" { inString = false }
                continue
            }
            switch char {
            case "\"": inString = true; out.append(char)
            case "{", "[":
                let next = chars[(index + 1)...].first { !$0.isWhitespace }
                out.append(char)
                if next == "}" || next == "]" { depth += 1 } else { depth += 1; out += pad(depth) }
            case "}", "]":
                depth -= 1
                if out.last == "{" || out.last == "[" { out.append(char) } else { out += pad(depth); out.append(char) }
            case ",": out.append(char); out += pad(depth)
            case ":": out += ": "
            case " ", "\n", "\t", "\r": break
            default: out.append(char)
            }
        }
        return out
    }
}
