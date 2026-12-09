import Foundation

/// Databases and collections made, renamed, copied and dropped, and their numbers, as the mongo-compass extension
/// has them: Create Database, Create Collection (capped, time series, clustered), Create View, Rename, Duplicate,
/// Drop, and Database and Collection Stats.
extension MongoSession {
    /// What a new collection is to be.
    public struct CollectionOptions: Sendable, Equatable {
        public enum Kind: String, Sendable, CaseIterable { case plain, capped, timeSeries, clustered }

        public var kind = Kind.plain
        /// Capped: its size in bytes, and at most this many documents (0: no limit).
        public var cappedSize = 1_048_576
        public var cappedMax = 0
        /// Time series: the time field, the field naming each series, and how far apart measurements are.
        public var timeField = "timestamp"
        public var metaField = ""
        public var granularity = "seconds"
        /// Time series and clustered: documents go after this many seconds (0: they stay).
        public var expireAfterSeconds = 0

        public init() {}

        public static let granularities = ["seconds", "minutes", "hours"]

        /// The `create` command's fields besides the name.
        public var fields: BSON.Document {
            var fields: BSON.Document = [:]
            switch kind {
            case .plain:
                break
            case .capped:
                fields["capped"] = .bool(true)
                fields["size"] = .int64(Int64(max(cappedSize, 4096)))
                if cappedMax > 0 { fields["max"] = .int64(Int64(cappedMax)) }
            case .timeSeries:
                var series: BSON.Document = ["timeField": .string(timeField.trimmingCharacters(in: .whitespaces))]
                let meta = metaField.trimmingCharacters(in: .whitespaces)
                if !meta.isEmpty { series["metaField"] = .string(meta) }
                series["granularity"] = .string(granularity)
                fields["timeseries"] = .document(series)
                if expireAfterSeconds > 0 { fields["expireAfterSeconds"] = .int64(Int64(expireAfterSeconds)) }
            case .clustered:
                fields["clusteredIndex"] = .document(["key": .document(["_id": .int32(1)]), "unique": .bool(true)])
                if expireAfterSeconds > 0 { fields["expireAfterSeconds"] = .int64(Int64(expireAfterSeconds)) }
            }
            return fields
        }
    }

    /// Why `name` can't be a collection's, or nil: MongoDB refuses empty names, `$`, the null character, and
    /// names starting with `system.`.
    public static func problem(withCollectionName name: String) -> String? {
        if name.isEmpty { return String(localized: "Name the collection.") }
        if name.contains("$") || name.contains("\0") { return String(localized: "A collection’s name has no $.") }
        if name.hasPrefix("system.") { return String(localized: "Names starting with system. are the server’s.") }
        return nil
    }

    /// Why `name` can't be a database's, or nil: no spaces, `/\. "$`, at most 63 characters.
    public static func problem(withDatabaseName name: String) -> String? {
        if name.isEmpty { return String(localized: "Name the database.") }
        if name.contains(where: { "/\\. \"$*<>:|?".contains($0) || $0 == "\0" }) { return String(localized: "A database’s name has no spaces or / \\ . \" $ * < > : | ?.") }
        if name.utf8.count > 63 { return String(localized: "Use at most 63 characters.") }
        return nil
    }

    /// Makes the collection; a database comes to be with its first collection.
    public func createCollection(_ database: String, _ name: String, options: CollectionOptions = .init()) async throws {
        var command: BSON.Document = ["create": .string(name)]
        for field in options.fields.fields { command[field.key] = field.value }
        _ = try await connected().run(command, database: database)
    }

    /// A view: `source`'s documents through `pipeline`, written as in mongosh.
    public func createView(_ database: String, _ name: String, source: String, pipeline: String) async throws {
        let stages = pipeline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : try MongoShell.pipeline(pipeline)
        _ = try await connected().run(["create": .string(name), "viewOn": .string(source), "pipeline": .array(stages)], database: database)
    }

    public func dropCollection(_ database: String, _ name: String) async throws {
        _ = try await connected().run(["drop": .string(name)], database: database)
    }

    /// Renames within the database; with `replacing`, a collection already called `to` is dropped first.
    public func renameCollection(_ database: String, from: String, to: String, replacing: Bool = false) async throws {
        _ = try await connected().run(["renameCollection": .string("\(database).\(from)"), "to": .string("\(database).\(to)"),
                                       "dropTarget": .bool(replacing)], database: "admin")
    }

    /// Copies the collection's documents on the server ($out) and then its indexes. Returns how many documents the
    /// copy has.
    public func duplicateCollection(_ database: String, from: String, to: String) async throws -> Int {
        let client = try connected()
        _ = try await client.run(["aggregate": .string(from), "pipeline": .array([.document(["$out": .string(to)])]), "cursor": .document([:])], database: database)
        let indexes = try await client.documents(try await client.run(["listIndexes": .string(from)], database: database), database: database, limit: nil)
        let copies: [BSON] = indexes.compactMap { index in
            guard index["name"]?.stringValue != "_id_" else { return nil }
            var copy = index
            copy["v"] = nil
            copy["ns"] = nil
            return .document(copy)
        }
        if !copies.isEmpty {
            _ = try await client.run(["createIndexes": .string(to), "indexes": .array(copies)], database: database)
        }
        return try await client.run(["count": .string(to)], database: database)["n"]?.int ?? 0
    }

    // MARK: Stats

    /// A database's numbers, from dbStats.
    public struct DatabaseStats: Sendable, Equatable {
        public var collections = 0
        public var views = 0
        public var documents = 0
        public var dataSize: Double = 0
        public var storageSize: Double = 0
        public var indexes = 0
        public var indexSize: Double = 0
        /// The disk it is on: used and total bytes, where the server says.
        public var diskUsed: Double?
        public var diskTotal: Double?

        public var averageDocument: Double? { documents > 0 ? dataSize / Double(documents) : nil }
    }

    public func databaseStats(_ database: String) async throws -> DatabaseStats {
        let reply = try await connected().run(["dbStats": .int32(1), "scale": .int32(1)], database: database)
        return Self.databaseStats(reply)
    }

    static func databaseStats(_ reply: BSON.Document) -> DatabaseStats {
        DatabaseStats(collections: reply["collections"]?.int ?? 0, views: reply["views"]?.int ?? 0, documents: reply["objects"]?.int ?? 0,
                      dataSize: reply["dataSize"]?.number ?? 0, storageSize: reply["storageSize"]?.number ?? 0, indexes: reply["indexes"]?.int ?? 0,
                      indexSize: reply["indexSize"]?.number ?? 0, diskUsed: reply["fsUsedSize"]?.number, diskTotal: reply["fsTotalSize"]?.number)
    }

    /// A collection's numbers and how it was made.
    public struct CollectionStats: Sendable, Equatable {
        public var documents = 0
        public var dataSize: Double = 0
        public var storageSize: Double = 0
        /// Space the storage engine holds for reuse.
        public var freeStorage: Double = 0
        public var indexes: [(name: String, size: Double)] = []
        /// How many shards hold it; 1 when it isn't sharded.
        public var shards = 1
        /// What it is: "collection", "view", "timeseries".
        public var type = "collection"
        public var capped = false
        public var cappedSize: Double?
        public var cappedMax: Int?
        public var timeField: String?
        public var metaField: String?
        public var granularity: String?
        public var clustered = false
        public var expireAfterSeconds: Int?
        public var viewOn: String?
        public var pipeline: String?
        public var validated = false

        public var indexSize: Double { indexes.reduce(0) { $0 + $1.size } }
        public var averageDocument: Double? { documents > 0 ? dataSize / Double(documents) : nil }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.documents == rhs.documents && lhs.dataSize == rhs.dataSize && lhs.storageSize == rhs.storageSize && lhs.freeStorage == rhs.freeStorage
                && lhs.indexes.map(\.name) == rhs.indexes.map(\.name) && lhs.indexes.map(\.size) == rhs.indexes.map(\.size) && lhs.shards == rhs.shards
                && lhs.type == rhs.type && lhs.capped == rhs.capped && lhs.cappedSize == rhs.cappedSize && lhs.cappedMax == rhs.cappedMax
                && lhs.timeField == rhs.timeField && lhs.metaField == rhs.metaField && lhs.granularity == rhs.granularity && lhs.clustered == rhs.clustered
                && lhs.expireAfterSeconds == rhs.expireAfterSeconds && lhs.viewOn == rhs.viewOn && lhs.pipeline == rhs.pipeline && lhs.validated == rhs.validated
        }
    }

    /// The collection's numbers from $collStats (summed over its shards) and its options from listCollections. A
    /// view has no numbers of its own: only what it reads and how.
    public func collectionStats(_ database: String, _ collection: String) async throws -> CollectionStats {
        let client = try connected()
        let listed = try await client.documents(
            try await client.run(["listCollections": .int32(1), "filter": .document(["name": .string(collection)])], database: database),
            database: database, limit: 1).first
        var stats = Self.collectionStats(options: listed)
        guard stats.type != "view" else { return stats }
        let reply = try await client.run(["aggregate": .string(collection), "pipeline": .array([.document(["$collStats": .document(["storageStats": .document([:])])])]),
                                          "cursor": .document([:])], database: database)
        let shards = try await client.documents(reply, database: database, limit: nil)
        Self.add(shards, to: &stats)
        return stats
    }

    static func collectionStats(options listed: BSON.Document?) -> CollectionStats {
        var stats = CollectionStats()
        stats.type = listed?["type"]?.stringValue ?? "collection"
        let options = listed?["options"]?.document ?? [:]
        stats.capped = options["capped"]?.boolValue ?? false
        stats.cappedSize = options["size"]?.number
        stats.cappedMax = options["max"]?.int.flatMap { $0 > 0 ? $0 : nil }
        if let series = options["timeseries"]?.document {
            stats.timeField = series["timeField"]?.stringValue
            stats.metaField = series["metaField"]?.stringValue
            stats.granularity = series["granularity"]?.stringValue
        }
        stats.clustered = options["clusteredIndex"] != nil
        stats.expireAfterSeconds = options["expireAfterSeconds"]?.int
        stats.viewOn = options["viewOn"]?.stringValue
        if let pipeline = options["pipeline"]?.array { stats.pipeline = BSON.array(pipeline).shell() }
        stats.validated = options["validator"]?.document.map { !$0.isEmpty } ?? false
        return stats
    }

    static func add(_ shards: [BSON.Document], to stats: inout CollectionStats) {
        var sizes: [String: Double] = [:]
        var order: [String] = []
        stats.shards = max(1, shards.count)
        for shard in shards {
            let storage = shard["storageStats"]?.document ?? [:]
            stats.documents += storage["count"]?.int ?? 0
            stats.dataSize += storage["size"]?.number ?? 0
            stats.storageSize += storage["storageSize"]?.number ?? 0
            stats.freeStorage += storage["freeStorageSize"]?.number ?? 0
            for field in storage["indexSizes"]?.document?.fields ?? [] {
                if sizes[field.key] == nil { order.append(field.key) }
                sizes[field.key, default: 0] += field.value.number ?? 0
            }
        }
        stats.indexes = order.map { ($0, sizes[$0] ?? 0) }
    }
}
