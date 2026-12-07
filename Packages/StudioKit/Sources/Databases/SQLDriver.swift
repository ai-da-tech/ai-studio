import Foundation

/// What the Databases page asks of one SQL database, each engine over its own protocol.
protocol SQLDriver: Sendable {
    /// The server's name and version, as the page shows it.
    func connect(_ connection: SQLConnection) async throws -> String
    func tree() async throws -> [SQLSession.Schema]
    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo]
    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo]
    /// Runs `sql`, reading at most `maxRows` rows; cancelling the task stops it on the server.
    func query(_ sql: String, maxRows: Int) async throws -> SQLResult
    /// The statement reading a page of a table's rows, and the one counting them.
    func page(_ schema: String, _ table: String, _ page: SQLSession.Page) -> String
    func count(_ schema: String, _ table: String, filter: String) -> String
    func explain(_ sql: String) async throws -> SQLResult
    func close() async
}

public struct SQLFailure: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

enum SQLText {
    /// The user's WHERE and ORDER BY, with those words or without.
    static func clauses(filter: String, orderBy: String) -> (filter: String, orderBy: String) {
        func strip(_ text: String, _ words: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let range = trimmed.range(of: "^\(words)\\s+", options: [.regularExpression, .caseInsensitive]) else { return trimmed }
            return String(trimmed[range.upperBound...])
        }
        let filter = strip(filter, "where")
        let order = strip(orderBy, "order\\s+by")
        return (filter.isEmpty ? "" : " WHERE \(filter)", order.isEmpty ? "" : " ORDER BY \(order)")
    }

    /// Schemas in the order their first object came.
    static func group(_ rows: [(schema: String, name: String, kind: SQLSession.Schema.Object.Kind)]) -> [SQLSession.Schema] {
        var order: [String] = []
        var objects: [String: [SQLSession.Schema.Object]] = [:]
        for row in rows {
            if objects[row.schema] == nil { order.append(row.schema) }
            objects[row.schema, default: []].append(.init(name: row.name, kind: row.kind))
        }
        return order.map { .init(schema: $0, objects: objects[$0] ?? []) }
    }

    /// Bytes as the grid shows them: hex of the first 64.
    static func hex(_ data: Data) -> String {
        "\\x" + data.prefix(64).map { String(format: "%02x", $0) }.joined() + (data.count > 64 ? "…" : "")
    }

    /// The text without a statement's final semicolon.
    static func statement(_ sql: String) -> String {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
    }
}

/// The engines not yet spoken natively, through the Node helper.
actor HelperDriver: SQLDriver {
    private let helper: NodeHelper

    init(script: URL) throws {
        helper = try NodeHelper(script: script)
    }

    func connect(_ connection: SQLConnection) async throws -> String {
        struct Answer: Decodable { let version: String }
        let answer: Answer = try await helper.call("connect", connection.params)
        return answer.version
    }

    func tree() async throws -> [SQLSession.Schema] { try await helper.call("tree") }

    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo] {
        try await helper.call("columns", ["schema": .string(schema), "table": .string(table)])
    }

    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo] {
        try await helper.call("indexes", ["schema": .string(schema), "table": .string(table)])
    }

    func query(_ sql: String, maxRows: Int) async throws -> SQLResult {
        try await helper.call("query", ["sql": .string(sql), "maxRows": .number(Double(maxRows))])
    }

    func rows(_ schema: String, _ table: String, _ page: SQLSession.Page) async throws -> SQLResult {
        try await helper.call("rows", ["schema": .string(schema), "table": .string(table), "where": .string(page.filter),
                                       "orderBy": .string(page.orderBy), "offset": .number(Double(page.offset)),
                                       "limit": .number(Double(page.limit))])
    }

    nonisolated func page(_ schema: String, _ table: String, _ page: SQLSession.Page) -> String { "" }
    nonisolated func count(_ schema: String, _ table: String, filter: String) -> String { "" }

    func explain(_ sql: String) async throws -> SQLResult {
        try await helper.call("explain", ["sql": .string(sql)])
    }

    func close() async { await helper.stop() }
}
