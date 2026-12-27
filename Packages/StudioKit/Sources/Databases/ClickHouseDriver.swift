import Foundation

/// ClickHouse over its HTTP interface: each statement a POST, rows read as TabSeparated so values come as ClickHouse
/// writes them, parameters bound by the server (`{name:Type}`), a statement stopped when its request is cancelled.
actor ClickHouseDriver: SQLDriver {
    private var base: URL?
    private var database = ""
    private var headers: [String: String] = [:]
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300
        configuration.httpAdditionalHeaders = ["User-Agent": "AI Studio"]
        session = URLSession(configuration: configuration)
    }

    func connect(_ connection: SQLConnection) async throws -> String {
        let secure = connection.ssl != false
        var components = URLComponents()
        components.scheme = secure ? "https" : "http"
        components.host = connection.host
        components.port = connection.port ?? (secure ? 8443 : 8123)
        components.path = "/"
        guard let url = components.url else { throw SQLFailure("\(connection.host) isn't a host ClickHouse can be reached at.") }
        base = url
        database = connection.database
        headers = ["X-ClickHouse-User": connection.user.isEmpty ? "default" : connection.user, "X-ClickHouse-Key": connection.password]
        let version = try await table("SELECT version()").rows.first?.first ?? ""
        return "ClickHouse \(version ?? "")"
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func tree() async throws -> [SQLSession.Schema] {
        let rows = try await table("""
            SELECT database, name, engine FROM system.tables
            WHERE database NOT IN ('system', 'INFORMATION_SCHEMA', 'information_schema')
            ORDER BY database = currentDatabase() DESC, database, name
            """).rows
        return SQLText.group(rows.map { row in
            (row[0] ?? "", row[1] ?? "", (row[2] ?? "").contains("View") ? .view : .table)
        })
    }

    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo] {
        try await self.table("""
            SELECT name, type, default_expression, is_in_primary_key FROM system.columns
            WHERE database = {s:String} AND table = {t:String} ORDER BY position
            """, parameters: ["s": schema, "t": table]).rows.map { row in
            let type = row[1] ?? ""
            return .init(name: row[0] ?? "", type: type, nullable: type.hasPrefix("Nullable("),
                         default: (row[2] ?? "").isEmpty ? nil : row[2], primaryKey: row[3] == "1")
        }
    }

    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo] {
        let parameters = ["s": schema, "t": table]
        let keys = try await self.table("SELECT sorting_key, primary_key FROM system.tables WHERE database = {s:String} AND name = {t:String}",
                                        parameters: parameters).rows.first
        let skipping = try await self.table("SELECT name, type, expr FROM system.data_skipping_indices WHERE database = {s:String} AND table = {t:String}",
                                            parameters: parameters).rows
        var list: [SQLSession.IndexInfo] = []
        let sorting = keys?[0] ?? "", primary = keys?[1] ?? ""
        if !primary.isEmpty { list.append(.init(name: "PRIMARY KEY", columns: primary, unique: false, primary: true)) }
        if !sorting.isEmpty, sorting != primary { list.append(.init(name: "ORDER BY", columns: sorting, unique: false, primary: false)) }
        for index in skipping {
            list.append(.init(name: index[0] ?? "", columns: "\(index[2] ?? "") (\(index[1] ?? ""))", unique: false, primary: false))
        }
        return list
    }

    func query(_ sql: String, maxRows: Int) async throws -> SQLResult {
        try await query(sql, maxRows: maxRows, readOnly: false)
    }

    /// `readOnly` has the server refuse anything that writes or changes the schema (`readonly=2`, which still lets
    /// the row limit be set).
    func query(_ sql: String, maxRows: Int, readOnly: Bool) async throws -> SQLResult {
        let started = Date.now
        let statement = SQLText.statement(sql)
        let guarded: [String: String] = readOnly ? ["readonly": "2"] : [:]
        // Statements that answer with rows go through a format; the others are commands.
        if statement.range(of: #"^(select|with|show|describe|desc|explain|exists)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            let answer = try await table(statement, settings: guarded.merging(["max_result_rows": String(maxRows + 1), "result_overflow_mode": "break"]) { $1 })
            return SQLResult(columns: answer.columns, rows: Array(answer.rows.prefix(maxRows)), affected: nil,
                             truncated: answer.rows.count > maxRows, elapsedMS: Self.milliseconds(since: started))
        }
        let (_, response) = try await send(statement, settings: guarded)
        let summary = response.value(forHTTPHeaderField: "X-ClickHouse-Summary").flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let written = (summary?["written_rows"] as? String).flatMap { Int($0) } ?? (summary?["written_rows"] as? Int) ?? 0
        return SQLResult(columns: [], rows: [], affected: written, truncated: false, elapsedMS: Self.milliseconds(since: started))
    }

    nonisolated func page(_ schema: String, _ table: String, _ page: SQLSession.Page) -> String {
        let clauses = SQLText.clauses(filter: page.filter, orderBy: page.orderBy)
        return "SELECT * FROM \(Self.name(schema, table))\(clauses.filter)\(clauses.orderBy) LIMIT \(page.limit) OFFSET \(page.offset)"
    }

    nonisolated func count(_ schema: String, _ table: String, filter: String) -> String {
        "SELECT count() FROM \(Self.name(schema, table))\(SQLText.clauses(filter: filter, orderBy: "").filter)"
    }

    func explain(_ sql: String) async throws -> SQLResult {
        try await query("EXPLAIN \(SQLText.statement(sql))", maxRows: 2000)
    }

    // MARK: - HTTP

    /// A statement's rows with their columns' names and types.
    private func table(_ sql: String, parameters: [String: String] = [:], settings: [String: String] = [:]) async throws
        -> (columns: [SQLResult.Column], rows: [[String?]]) {
        var settings = settings
        settings["default_format"] = "TabSeparatedWithNamesAndTypes"
        settings["cancel_http_readonly_queries_on_client_close"] = "1"
        let (data, _) = try await send(sql, parameters: parameters, settings: settings)
        return Self.tabSeparated(data)
    }

    private func send(_ sql: String, parameters: [String: String] = [:], settings: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        guard let base else { throw SQLFailure("Not connected.") }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        var items = settings.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        items += parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: "param_\($0.key)", value: $0.value) }
        if !database.isEmpty { items.append(URLQueryItem(name: "database", value: database)) }
        components.queryItems = items
        // `+` is a space in a query string to ClickHouse.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.httpBody = Data(sql.utf8)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw SQLFailure("\(base.host() ?? "ClickHouse") can't be reached: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else { throw SQLFailure("ClickHouse didn't answer over HTTP.") }
        guard http.statusCode == 200 else {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SQLFailure(text.isEmpty ? "ClickHouse answered \(http.statusCode)." : text)
        }
        try Self.checkResponseTail(data)
        return (data, http)
    }

    // An error after the rows began comes at the end of the body.
    static func checkResponseTail(_ data: Data) throws {
        // The byte boundary may split a UTF-8 character before the error.
        let tail = String(decoding: data.suffix(4096), as: UTF8.self)
        if let range = tail.range(of: "\nCode: ", options: .backwards),
           tail[range.upperBound...].contains("DB::Exception") {
            throw SQLFailure(String(tail[tail.index(after: range.lowerBound)...]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// TabSeparatedWithNamesAndTypes: names, types, then rows; `\N` is NULL, the rest escaped with backslashes.
    static func tabSeparated(_ data: Data) -> (columns: [SQLResult.Column], rows: [[String?]]) {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard lines.count >= 2 else { return ([], []) }
        let fields = { (line: Data.SubSequence) in line.split(separator: 0x09, omittingEmptySubsequences: false) }
        let names = fields(lines[0]).map { unescape($0) ?? "" }
        let types = fields(lines[1]).map { unescape($0) ?? "" }
        let columns = names.enumerated().map { SQLResult.Column(name: $0.element, type: $0.offset < types.count ? types[$0.offset] : "") }
        let rows = lines.dropFirst(2).map { fields($0).map(unescape) }
        return (columns, Array(rows))
    }

    static func unescape(_ field: Data.SubSequence) -> String? {
        if field.elementsEqual([0x5C, 0x4E]) { return nil }
        guard field.contains(0x5C) else { return String(decoding: field, as: UTF8.self) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(field.count)
        var escaped = false
        for byte in field {
            if escaped {
                switch byte {
                case UInt8(ascii: "n"): bytes.append(0x0A)
                case UInt8(ascii: "t"): bytes.append(0x09)
                case UInt8(ascii: "r"): bytes.append(0x0D)
                case UInt8(ascii: "0"): bytes.append(0x00)
                case UInt8(ascii: "b"): bytes.append(0x08)
                case UInt8(ascii: "f"): bytes.append(0x0C)
                case UInt8(ascii: "a"): bytes.append(0x07)
                case UInt8(ascii: "v"): bytes.append(0x0B)
                default: bytes.append(byte)
                }
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else {
                bytes.append(byte)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func name(_ schema: String, _ table: String) -> String {
        func quote(_ identifier: String) -> String { "`" + identifier.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "`", with: "\\`") + "`" }
        return "\(quote(schema)).\(quote(table))"
    }

    static func milliseconds(since start: Date) -> Int { Int(Date.now.timeIntervalSince(start) * 1000) }
}
