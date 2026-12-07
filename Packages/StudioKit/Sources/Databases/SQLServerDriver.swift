import Foundation

/// SQL Server and Azure SQL over TDS: encrypted whenever the server has a certificate, a batch's rows read until
/// there are enough and the rest stopped with ATTENTION, as a cancelled batch is.
actor SQLServerDriver: SQLDriver {
    private var link: TDSLink?
    /// Batches in turn: one's answer is read to its end before the next is sent.
    private var tail: Task<Void, Never>?
    private var next = 0

    func connect(_ connection: SQLConnection) async throws -> String {
        link = try await TDSLink.open(connection)
        let version = try await run("SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64))", maxRows: 1).rows.first?.first ?? ""
        return "SQL Server \(version ?? "")"
    }

    func close() async {
        await link?.close()
        link = nil
    }

    func tree() async throws -> [SQLSession.Schema] {
        let rows = try await run("""
            SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM INFORMATION_SCHEMA.TABLES
            ORDER BY CASE WHEN TABLE_SCHEMA = 'dbo' THEN 0 ELSE 1 END, TABLE_SCHEMA, TABLE_NAME
            """, maxRows: 1_000_000).rows
        return SQLText.group(rows.map { ($0[0] ?? "", $0[1] ?? "", $0[2] == "VIEW" ? .view : .table) })
    }

    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo] {
        try await run("""
            SELECT c.COLUMN_NAME, c.DATA_TYPE, c.CHARACTER_MAXIMUM_LENGTH, c.IS_NULLABLE, c.COLUMN_DEFAULT,
                   CASE WHEN EXISTS (SELECT 1 FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
                     JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k ON k.CONSTRAINT_NAME = tc.CONSTRAINT_NAME AND k.TABLE_SCHEMA = tc.TABLE_SCHEMA
                     WHERE tc.CONSTRAINT_TYPE = 'PRIMARY KEY' AND k.TABLE_SCHEMA = c.TABLE_SCHEMA AND k.TABLE_NAME = c.TABLE_NAME
                       AND k.COLUMN_NAME = c.COLUMN_NAME) THEN 1 ELSE 0 END
            FROM INFORMATION_SCHEMA.COLUMNS c WHERE c.TABLE_SCHEMA = \(Self.literal(schema)) AND c.TABLE_NAME = \(Self.literal(table))
            ORDER BY c.ORDINAL_POSITION
            """, maxRows: 100_000).rows.map { row in
            let type = row[1] ?? ""
            let length = row[2].map { $0 == "-1" ? "(max)" : "(\($0))" } ?? ""
            return .init(name: row[0] ?? "", type: type + length, nullable: row[3] == "YES", default: row[4], primaryKey: row[5] == "1")
        }
    }

    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo] {
        try await run("""
            SELECT i.name, STRING_AGG(col.name, ', ') WITHIN GROUP (ORDER BY ic.key_ordinal), i.is_unique, i.is_primary_key
            FROM sys.indexes i JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
            JOIN sys.columns col ON col.object_id = ic.object_id AND col.column_id = ic.column_id
            WHERE i.object_id = OBJECT_ID(QUOTENAME(\(Self.literal(schema))) + N'.' + QUOTENAME(\(Self.literal(table)))) AND i.name IS NOT NULL
            GROUP BY i.name, i.is_unique, i.is_primary_key ORDER BY i.name
            """, maxRows: 100_000).rows.map { row in
            .init(name: row[0] ?? "", columns: row[1] ?? "", unique: row[2] == "true", primary: row[3] == "true")
        }
    }

    func query(_ sql: String, maxRows: Int) async throws -> SQLResult {
        try await run(sql, maxRows: maxRows)
    }

    nonisolated func page(_ schema: String, _ table: String, _ page: SQLSession.Page) -> String {
        let clauses = SQLText.clauses(filter: page.filter, orderBy: page.orderBy)
        let order = clauses.orderBy.isEmpty ? " ORDER BY (SELECT NULL)" : clauses.orderBy
        return "SELECT * FROM \(Self.name(schema, table))\(clauses.filter)\(order) OFFSET \(page.offset) ROWS FETCH NEXT \(page.limit) ROWS ONLY"
    }

    nonisolated func count(_ schema: String, _ table: String, filter: String) -> String {
        "SELECT COUNT_BIG(*) FROM (SELECT TOP (\(SQLSession.countLimit + 1)) 1 AS one FROM \(Self.name(schema, table))\(SQLText.clauses(filter: filter, orderBy: "").filter)) AS counted"
    }

    /// The estimated plan as text, the statement not run: SHOWPLAN must be alone in its batch.
    func explain(_ sql: String) async throws -> SQLResult {
        _ = try await run("SET SHOWPLAN_TEXT ON", maxRows: 0)
        do {
            let result = try await run(sql, maxRows: 2000)
            _ = try? await run("SET SHOWPLAN_TEXT OFF", maxRows: 0)
            return result
        } catch {
            // A cancelled task can't wait: the OFF goes after it in turn all the same.
            let previous = tail, link = link, id = take()
            if let link {
                tail = Task {
                    _ = await previous?.value
                    _ = try? await link.execute(id, "SET SHOWPLAN_TEXT OFF", maxRows: 0)
                }
            }
            throw error
        }
    }

    static func name(_ schema: String, _ table: String) -> String {
        func quote(_ identifier: String) -> String { "[" + identifier.replacingOccurrences(of: "]", with: "]]") + "]" }
        return "\(quote(schema)).\(quote(table))"
    }

    /// A Unicode string literal; T-SQL has no escapes in it but the doubled quote.
    static func literal(_ text: String) -> String {
        "N'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    // MARK: - Running batches

    private func take() -> Int {
        next += 1
        return next
    }

    private func run(_ sql: String, maxRows: Int) async throws -> SQLResult {
        guard let link else { throw SQLFailure("Not connected.") }
        let previous = tail
        let id = take()
        let task = Task {
            _ = await previous?.value
            return try await link.execute(id, sql, maxRows: maxRows)
        }
        tail = Task { _ = try? await task.value }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await link.attention(id) }
        }
        try Task.checkCancellation()
        return result
    }
}
