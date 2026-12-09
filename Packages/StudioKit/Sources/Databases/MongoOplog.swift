import Foundation

/// A replica set's oplog and a database's profiler, as the mongo-compass extension opens them (local.oplog.rs and
/// system.profile, newest first; the profiling level and slowms), read here into entries one can filter and follow.
extension MongoSession {
    // MARK: - Oplog

    public struct OplogEntry: Sendable, Identifiable, Equatable {
        public enum Kind: String, CaseIterable, Sendable {
            case insert = "i", update = "u", delete = "d", command = "c", noop = "n"
        }

        /// The timestamp, `t` seconds and `i` the order within them.
        public var t: UInt32
        public var i: UInt32
        public var time: Date
        public var kind: Kind?
        public var op: String
        public var namespace: String
        /// The document inserted, the change made, the command run.
        public var object: BSON.Document
        /// Which document an update changed.
        public var target: BSON.Document?
        public var raw: BSON.Document
        /// Its place in a batch (applyOps): MongoDB writes a multi-document insert or delete, and a transaction,
        /// as one entry holding them all, unfolded here.
        public var part: Int?
        public var batchSize = 1
        public var inTransaction = false

        public var id: String { part.map { "\(t).\(i).\($0)" } ?? "\(t).\(i)" }

        /// One line: the document's _id and what was done.
        public var summary: String {
            switch kind {
            case .insert:
                return Self.short(object)
            case .update:
                let id = target?["_id"].map { "_id: " + $0.shell(width: 1000) } ?? ""
                return [id, Self.short(object)].filter { !$0.isEmpty }.joined(separator: " · ")
            case .delete:
                return object["_id"].map { "_id: " + $0.shell(width: 1000) } ?? Self.short(object)
            case .command:
                if let operations = object["applyOps"]?.array {
                    return String(localized: "Transaction of \(operations.count) operations")
                }
                return Self.short(object)
            case .noop:
                return object["msg"]?.stringValue ?? Self.short(object)
            case nil:
                return Self.short(object)
            }
        }

        static func short(_ document: BSON.Document) -> String {
            let text = BSON.document(document).shell(width: 10_000)
            return text.count > 300 ? String(text.prefix(300)) + "…" : text
        }
    }

    public struct OplogFilter: Sendable, Equatable {
        /// A database (`shop`) or a collection (`shop.orders`); empty for all.
        public var namespace = ""
        public var kinds: Set<OplogEntry.Kind> = [.insert, .update, .delete, .command]

        public init() {}

        /// The server's filter: an entry matches itself, or through an operation of its batch.
        var bson: BSON.Document {
            var parts: [BSON] = []
            if let namespace = namespaceCondition {
                parts.append(.document(["$or": .array([.document(["ns": namespace]), .document(["o.applyOps.ns": namespace])])]))
            }
            if kinds.count < OplogEntry.Kind.allCases.count {
                let ops = BSON.document(["$in": .array(OplogEntry.Kind.allCases.filter { kinds.contains($0) }.map { .string($0.rawValue) })])
                parts.append(.document(["$or": .array([.document(["op": ops]), .document(["o.applyOps.op": ops])])]))
            }
            return parts.isEmpty ? [:] : parts.count == 1 ? parts[0].document ?? [:] : ["$and": .array(parts)]
        }

        private var namespaceCondition: BSON? {
            let namespace = namespace.trimmingCharacters(in: .whitespaces)
            if namespace.isEmpty { return nil }
            if namespace.contains(".") { return .string(namespace) }
            // A database's collections and its commands (`shop.$cmd`).
            return .regex(pattern: "^" + NSRegularExpression.escapedPattern(for: namespace) + "\\.", options: "")
        }

        /// The same test for one unfolded operation.
        public func matches(_ entry: OplogEntry) -> Bool {
            let namespace = namespace.trimmingCharacters(in: .whitespaces)
            if !namespace.isEmpty {
                if namespace.contains(".") ? entry.namespace != namespace : !entry.namespace.hasPrefix(namespace + ".") { return false }
            }
            return entry.kind.map { kinds.contains($0) } ?? true
        }
    }

    /// How far back the oplog goes, and how full it is.
    public struct OplogWindow: Sendable, Equatable {
        public var first: Date?
        public var last: Date?
        public var usedBytes: Double = 0
        public var maxBytes: Double = 0

        public var hours: Double? {
            guard let first, let last else { return nil }
            return last.timeIntervalSince(first) / 3600
        }
    }

    public func oplogWindow() async throws -> OplogWindow {
        let client = try connected()
        var window = OplogWindow()
        let stats = try await client.run(["collStats": .string("oplog.rs")], database: "local")
        window.usedBytes = stats["size"]?.number ?? 0
        window.maxBytes = stats["maxSize"]?.number ?? 0
        for (direction, key) in [(Int32(1), \OplogWindow.first), (Int32(-1), \OplogWindow.last)] {
            let reply = try await client.run(["find": .string("oplog.rs"), "sort": .document(["$natural": .int32(direction)]), "limit": .int32(1),
                                              "projection": .document(["ts": .int32(1), "wall": .int32(1)]), "singleBatch": .bool(true)], database: "local")
            if let entry = try await client.documents(reply, database: "local", limit: 1).first { window[keyPath: key] = Self.time(of: entry) }
        }
        return window
    }

    /// The newest entries first; with `after`, only those after that timestamp, oldest first.
    public func oplog(_ filter: OplogFilter, limit: Int, after: (t: UInt32, i: UInt32)? = nil) async throws -> [OplogEntry] {
        var query = filter.bson
        if let after {
            query["ts"] = .document(["$gt": .timestamp(t: after.t, i: after.i)])
        }
        let command: BSON.Document = ["find": .string("oplog.rs"), "filter": .document(query),
                                      "sort": .document(["$natural": .int32(after == nil ? -1 : 1)]), "limit": .int32(Int32(clamping: limit))]
        let client = try connected()
        let reply = try await client.run(command, database: "local")
        let documents = try await client.documents(reply, database: "local", limit: limit)
        let entries = documents.flatMap { Self.oplogEntries($0, newestFirst: after == nil) }.filter(filter.matches)
        return Array(entries.prefix(limit))
    }

    /// An entry, or the operations of its batch.
    static func oplogEntries(_ document: BSON.Document, newestFirst: Bool = false) -> [OplogEntry] {
        guard let entry = oplogEntry(document) else { return [] }
        guard entry.kind == .command, let operations = entry.object["applyOps"]?.array else { return [entry] }
        let transaction = document["lsid"] != nil || document["txnNumber"] != nil || document["prevOpTime"] != nil
        let parts = operations.enumerated().compactMap { index, item -> OplogEntry? in
            guard let operation = item.document, let op = operation["op"]?.stringValue else { return nil }
            return OplogEntry(t: entry.t, i: entry.i, time: entry.time, kind: OplogEntry.Kind(rawValue: op), op: op,
                              namespace: operation["ns"]?.stringValue ?? "", object: operation["o"]?.document ?? [:],
                              target: operation["o2"]?.document, raw: operation, part: index, batchSize: operations.count,
                              inTransaction: transaction)
        }
        return newestFirst ? parts.reversed() : parts
    }

    static func oplogEntry(_ document: BSON.Document) -> OplogEntry? {
        guard case .timestamp(let t, let i)? = document["ts"], let op = document["op"]?.stringValue else { return nil }
        return OplogEntry(t: t, i: i, time: time(of: document) ?? Date(timeIntervalSince1970: Double(t)), kind: OplogEntry.Kind(rawValue: op), op: op,
                          namespace: document["ns"]?.stringValue ?? "", object: document["o"]?.document ?? [:],
                          target: document["o2"]?.document, raw: document)
    }

    static func time(of entry: BSON.Document) -> Date? {
        if case .date(let ms)? = entry["wall"] { return Date(timeIntervalSince1970: Double(ms) / 1000) }
        if case .timestamp(let t, _)? = entry["ts"] { return Date(timeIntervalSince1970: Double(t)) }
        return nil
    }

    // MARK: - Profiler

    public struct Profiler: Sendable, Equatable {
        /// 0 off, 1 slow operations, 2 all.
        public var level = 0
        public var slowMS = 100
        /// The share of slow operations recorded.
        public var sampleRate = 1.0

        public init(level: Int = 0, slowMS: Int = 100, sampleRate: Double = 1.0) {
            self.level = level
            self.slowMS = slowMS
            self.sampleRate = sampleRate
        }
    }

    public struct ProfiledOperation: Sendable, Identifiable, Equatable {
        public var id: Int
        public var time: Date
        public var op: String
        public var namespace: String
        public var millis: Int
        public var docsExamined: Int?
        public var keysExamined: Int?
        public var returned: Int?
        public var planSummary: String?
        public var user: String?
        public var app: String?
        /// The command, as mongosh writes it.
        public var command: String
        public var raw: BSON.Document

        /// Examined for each one returned; high when no index fits.
        public var examinedPerReturned: Double? {
            guard let docsExamined, let returned, docsExamined > 0 else { return nil }
            return Double(docsExamined) / Double(max(returned, 1))
        }
    }

    public func profiler(_ database: String) async throws -> Profiler {
        let reply = try await connected().run(["profile": .int32(-1)], database: database)
        return Profiler(level: reply["was"]?.int ?? 0, slowMS: reply["slowms"]?.int ?? 100, sampleRate: reply["sampleRate"]?.number ?? 1)
    }

    public func setProfiler(_ database: String, _ profiler: Profiler) async throws {
        _ = try await connected().run(["profile": .int32(Int32(profiler.level)), "slowms": .int32(Int32(clamping: profiler.slowMS)),
                                       "sampleRate": .double(min(max(profiler.sampleRate, 0), 1))], database: database)
    }

    /// What the profiler recorded, newest first; `namespace` a collection of the database, `slowerThan` in ms.
    public func profiled(_ database: String, collection: String = "", slowerThan: Int = 0, limit: Int) async throws -> [ProfiledOperation] {
        var filter: BSON.Document = [:]
        let collection = collection.trimmingCharacters(in: .whitespaces)
        if !collection.isEmpty { filter["ns"] = .string("\(database).\(collection)") }
        if slowerThan > 0 { filter["millis"] = .document(["$gte": .int32(Int32(clamping: slowerThan))]) }
        let client = try connected()
        let reply = try await client.run(["find": .string("system.profile"), "filter": .document(filter), "sort": .document(["ts": .int32(-1)]),
                                          "limit": .int32(Int32(clamping: limit))], database: database)
        return try await client.documents(reply, database: database, limit: limit).enumerated().map { Self.profiledOperation($1, index: $0) }
    }

    static func profiledOperation(_ document: BSON.Document, index: Int) -> ProfiledOperation {
        var time = Date.distantPast
        if case .date(let ms)? = document["ts"] { time = Date(timeIntervalSince1970: Double(ms) / 1000) }
        let command = document["command"]?.document ?? document["query"]?.document ?? [:]
        // A command is named by what it ran: aggregate, count, distinct…
        var op = document["op"]?.stringValue ?? ""
        if op == "command", let name = command.fields.first?.key { op = name }
        return ProfiledOperation(id: index, time: time, op: op, namespace: document["ns"]?.stringValue ?? "",
                                 millis: document["millis"]?.int ?? 0, docsExamined: document["docsExamined"]?.int,
                                 keysExamined: document["keysExamined"]?.int, returned: document["nreturned"]?.int,
                                 planSummary: document["planSummary"]?.stringValue, user: document["user"]?.stringValue,
                                 app: document["appName"]?.stringValue,
                                 command: BSON.document(command.fields.isEmpty ? [:] : BSON.Document(command.fields.filter { !$0.key.hasPrefix("$") && $0.key != "lsid" }))
                                    .shell(width: 10_000),
                                 raw: document)
    }

    /// Empties system.profile: the profiler is turned off for the drop, then set back as it was.
    public func clearProfile(_ database: String) async throws {
        let was = try await profiler(database)
        var off = was
        off.level = 0
        try await setProfiler(database, off)
        do {
            _ = try await connected().run(["drop": .string("system.profile")], database: database)
        } catch let error as MongoError where error.code == 26 {
            // There was nothing to drop.
        }
        try await setProfiler(database, was)
    }
}
