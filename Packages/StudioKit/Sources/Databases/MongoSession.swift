import Foundation

/// One MongoDB deployment over its own protocol: what the documents, aggregation, schema, indexes and explain views
/// ask of it. Queries are written as in mongosh and read with the parser ported from the mongo-compass extension.
public actor MongoSession {
    public struct Server: Decodable, Sendable {
        public let topology: String
        public let version: String?
        public let setName: String?
    }

    public struct Database: Decodable, Sendable, Hashable {
        public let name: String
        public let sizeOnDisk: Double?
    }

    public struct Collection: Decodable, Sendable, Hashable {
        public let name: String
        public let type: String?
    }

    /// What the query bar holds.
    public struct Query: Sendable, Equatable {
        public var filter = ""
        public var project = ""
        public var sort = ""
        public var collation = ""
        public var skip = 0
        public var limit = 20
        public var maxTimeMS = 60_000

        public init() {}
    }

    public struct Found: Sendable {
        public let documents: [BSONDocument]
        /// Documents matching the filter; nil when counting failed.
        public let count: Int?
        /// The collection's documents, estimated.
        public let totalCount: Int?
        public let elapsedMS: Int
        /// More match than were counted: `count` is where counting stopped.
        public var countIsCapped = false

        public init(documents: [BSONDocument], count: Int?, totalCount: Int?, elapsedMS: Int, countIsCapped: Bool = false) {
            self.documents = documents
            self.count = count
            self.totalCount = totalCount
            self.elapsedMS = elapsedMS
            self.countIsCapped = countIsCapped
        }
    }

    /// Matches are counted up to this many, in a few seconds at most: on a large collection counting them all takes
    /// longer than the page they're for.
    public static let countLimit = 10_000
    static let countTimeMS = 5_000

    public struct Index: Sendable, Hashable, Identifiable {
        public let name: String
        public let key: String
        public let unique: Bool
        public let sparse: Bool
        public let hidden: Bool
        public let expireAfterSeconds: Double?
        public let partial: String?
        /// Times the index was used, summed over a sharded collection's shards; nil when $indexStats gave nothing.
        public let ops: Double?
        /// Since when it is counted: the earliest of the shards'.
        public let since: String?
        /// Its fields with their direction or kind ("1", "-1", "text", "2dsphere", "hashed"), in order.
        public var fields: [KeyField] = []
        /// Bytes on disk, summed over the shards; nil when $collStats gave nothing.
        public var size: Int?
        public var collation: String?
        /// Still being built (listIndexes's buildUUID, or an index build in progress).
        public var building = false
        public var id: String { name }

        public struct KeyField: Sendable, Hashable {
            public let field: String
            public let kind: String
        }

        /// regular, text, 2d, 2dsphere, hashed, wildcard, as Compass calls them.
        public var type: String {
            let kinds = fields.map(\.kind)
            for special in ["text", "2dsphere", "2d", "hashed"] where kinds.contains(special) { return special }
            if fields.contains(where: { $0.field == "$**" || $0.field.hasSuffix(".$**") }) { return "wildcard" }
            return "regular"
        }

        public init(name: String, key: String, unique: Bool, sparse: Bool, hidden: Bool, expireAfterSeconds: Double?, partial: String?,
                    ops: Double?, since: String?, fields: [KeyField] = [], size: Int? = nil, collation: String? = nil, building: Bool = false) {
            self.name = name
            self.key = key
            self.unique = unique
            self.sparse = sparse
            self.hidden = hidden
            self.expireAfterSeconds = expireAfterSeconds
            self.partial = partial
            self.ops = ops
            self.since = since
            self.fields = fields
            self.size = size
            self.collation = collation
            self.building = building
        }
    }

    /// A collection's indexes, and why their usage couldn't be read when it couldn't (no right to $indexStats).
    public struct Indexes: Sendable {
        public let indexes: [Index]
        public let usageError: String?
    }

    public struct Schema: Decodable, Sendable {
        public let sampledDocuments: Int
        public let totalDocuments: Int?
        public let fields: [Field]
        public let suggestions: [String]
        public let elapsedMS: Int

        public struct Field: Decodable, Sendable, Identifiable {
            public let path: String
            public let name: String
            public let count: Int
            public let probability: Double
            public let types: [FieldType]
            public var id: String { path }
        }

        public struct FieldType: Decodable, Sendable, Identifiable {
            public let name: String
            public let count: Int
            public let probability: Double
            public let unique: Int?
            public let min: JSONScalar?
            public let max: JSONScalar?
            public let average: Double?
            public let minLength: Int?
            public let maxLength: Int?
            public let fields: [Field]?
            public var id: String { name }
        }
    }

    public struct Explain: Decodable, Sendable {
        public let tree: [Node]
        public let insights: [String]
        public let executionStats: Stats?
        public let elapsedMS: Int?
        public let rawText: String

        public struct Node: Decodable, Sendable, Identifiable {
            public let stage: String
            public let description: String
            public let details: [String: String]
            public let children: [Node]
            public var id: String { stage + description + details.description }
        }

        public struct Stats: Decodable, Sendable {
            public let nReturned: Int?
            public let executionTimeMillis: Int?
            public let totalKeysExamined: Int?
            public let totalDocsExamined: Int?
        }
    }

    private var client: MongoClient?
    public private(set) var server: Server?

    public init() {}

    public func connect(_ uri: String) async throws -> Server {
        await client?.close()
        let client = MongoClient(try MongoURI(uri))
        self.client = client
        let hello = try await client.connect()
        let build = try? await client.run(["buildInfo": .int32(1)], database: "admin")
        let topology = hello["msg"] == .string("isdbgrid") ? "sharded" : hello["setName"] != nil ? "replicaSet" : "standalone"
        let server = Server(topology: topology, version: build?["version"]?.stringValue, setName: hello["setName"]?.stringValue)
        self.server = server
        return server
    }

    public func close() async {
        await client?.close()
        client = nil
    }

    func connectedClient() throws -> MongoClient { try connected() }

    private func connected() throws -> MongoClient {
        guard let client else { throw MongoError(code: 0, message: "Not connected.") }
        return client
    }

    public func databases() async throws -> [Database] {
        let reply = try await connected().run(["listDatabases": .int32(1), "authorizedDatabases": .bool(true)], database: "admin")
        return (reply["databases"]?.array ?? []).compactMap(\.document)
            .map { Database(name: $0["name"]?.stringValue ?? "", sizeOnDisk: $0["sizeOnDisk"]?.number) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    public func collections(in database: String) async throws -> [Collection] {
        let client = try connected()
        let reply = try await client.run(["listCollections": .int32(1), "nameOnly": .bool(false), "authorizedCollections": .bool(true)], database: database)
        return try await client.documents(reply, database: database, limit: nil)
            .map { Collection(name: $0["name"]?.stringValue ?? "", type: $0["type"]?.stringValue) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    public func find(_ database: String, _ collection: String, _ query: Query) async throws -> Found {
        let started = Date.now
        let client = try connected()
        let filter = try MongoShell.document(query.filter)
        let limit = query.limit > 0 ? query.limit : 20
        var command: BSON.Document = ["find": .string(collection), "filter": filter, "skip": .int64(Int64(query.skip)),
                                      "limit": .int64(Int64(limit)), "batchSize": .int64(Int64(limit)), "singleBatch": .bool(true),
                                      "maxTimeMS": .int64(Int64(query.maxTimeMS))]
        let projection = try MongoShell.document(query.project)
        if projection.document?.isEmpty == false { command["projection"] = projection }
        let sort = try MongoShell.sort(query.sort)
        if sort.document?.isEmpty == false { command["sort"] = sort }
        if !query.collation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { command["collation"] = try MongoShell.document(query.collation) }
        let documents = try await Self.timed(query.maxTimeMS) {
            try await client.documents(try await client.run(command, database: database), database: database, limit: limit)
        }
        // The collection's total from its metadata (fast, estimated); without a filter that is also how many match.
        // With one, matches are counted up to `countLimit`, for a few seconds at most.
        let time = Int64(min(query.maxTimeMS, Self.countTimeMS))
        let total = try? await client.run(["count": .string(collection), "maxTimeMS": .int64(time)], database: database)["n"]?.int
        var count: Int?
        var capped = false
        if filter.document?.isEmpty != false {
            count = total
        } else {
            let counted = try? await client.run(["aggregate": .string(collection),
                                                 "pipeline": .array([.document(["$match": filter]), .document(["$limit": .int64(Int64(Self.countLimit + 1))]),
                                                                     .document(["$group": .document(["_id": .int32(1), "n": .document(["$sum": .int32(1)])])])]),
                                                 "cursor": .document([:]), "maxTimeMS": .int64(time)], database: database)
            if let counted {
                let n = counted["cursor"]?.document?["firstBatch"]?.array?.first?.document?["n"]?.int ?? 0
                capped = n > Self.countLimit
                count = min(n, Self.countLimit)
            }
        }
        return Found(documents: documents.map(Self.shown), count: count, totalCount: total, elapsedMS: Self.milliseconds(since: started), countIsCapped: capped)
    }

    /// The pipeline's first `limit` documents; a pipeline with $out or $merge runs whole.
    public func aggregate(_ database: String, _ collection: String, pipeline: String, limit: Int, maxTimeMS: Int) async throws -> Found {
        let started = Date.now
        let client = try connected()
        var stages = try MongoShell.pipeline(pipeline)
        let writes = stages.contains { $0.document?["$out"] != nil || $0.document?["$merge"] != nil }
        if limit > 0, !writes { stages.append(.document(["$limit": .int64(Int64(limit))])) }
        let documents = try await Self.timed(maxTimeMS) {
            let reply = try await client.run(["aggregate": .string(collection), "pipeline": .array(stages), "cursor": .document([:]),
                                              "maxTimeMS": .int64(Int64(maxTimeMS))], database: database)
            return try await client.documents(reply, database: database, limit: nil)
        }
        return Found(documents: documents.map(Self.shown), count: nil, totalCount: nil, elapsedMS: Self.milliseconds(since: started))
    }

    /// One document or an array of them, written as in mongosh. Returns how many went in.
    public func insert(_ database: String, _ collection: String, documents: String) async throws -> Int {
        let parsed = try MongoShell.document(documents)
        return try await insert(database, collection, items: parsed.array ?? [parsed])
    }

    /// Inserts documents already read; those without an `_id` get one.
    func insert(_ database: String, _ collection: String, items: [BSON]) async throws -> Int {
        let prepared: [BSON] = items.map { item in
            guard var document = item.document else { return item }
            if document["_id"] == nil { document.fields.insert(("_id", .objectId(BSON.newObjectId())), at: 0) }
            return .document(document)
        }
        let reply = try await connected().run(["insert": .string(collection), "documents": .array(prepared), "ordered": .bool(true)], database: database)
        try Self.checkWrites(reply)
        return reply["n"]?.int ?? 0
    }

    /// Replaces the document with this `_id` (canonical Extended JSON) by `document`. True when one changed.
    public func replace(_ database: String, _ collection: String, id: String, with document: String) async throws -> Bool {
        let replacement = try MongoShell.document(document)
        if replacement.document?.keys.contains(where: { $0.hasPrefix("$") }) == true {
            throw MongoError(code: 0, message: "Replacement document must not contain atomic operators")
        }
        let reply = try await connected().run(["update": .string(collection), "updates": .array([.document([
            "q": .document(["_id": try Self.id(id)]), "u": replacement, "multi": .bool(false), "upsert": .bool(false)
        ])])], database: database)
        try Self.checkWrites(reply)
        return (reply["n"]?.int ?? 0) > 0
    }

    public func delete(_ database: String, _ collection: String, id: String) async throws -> Bool {
        let reply = try await connected().run(["delete": .string(collection), "deletes": .array([.document([
            "q": .document(["_id": try Self.id(id)]), "limit": .int32(1)
        ])])], database: database)
        try Self.checkWrites(reply)
        return (reply["n"]?.int ?? 0) > 0
    }

    /// Updates the documents matching `filter` with an update document or pipeline, in mongosh syntax: the first
    /// one, or all with `many`. Returns how many matched and changed, and the `_id` of one inserted by `upsert`.
    public func update(_ database: String, _ collection: String, filter: String, update: String, many: Bool, upsert: Bool = false)
        async throws -> (matched: Int, modified: Int, upserted: String?) {
        let change = try MongoShell.document(update)
        if let fields = change.document, !fields.keys.isEmpty, !fields.keys.allSatisfy({ $0.hasPrefix("$") }) {
            throw MongoError(code: 0, message: "An update takes operators such as $set, or a pipeline; to replace a document whole, replace it.")
        }
        let reply = try await connected().run(["update": .string(collection), "updates": .array([.document([
            "q": try MongoShell.document(filter), "u": change, "multi": .bool(many), "upsert": .bool(upsert)
        ])])], database: database)
        try Self.checkWrites(reply)
        let upserted = reply["upserted"]?.array?.first?.document?["_id"]?.shell()
        return (reply["n"]?.int ?? 0, reply["nModified"]?.int ?? 0, upserted)
    }

    /// Deletes the documents matching `filter`, all of them or the first. Returns how many went.
    public func delete(_ database: String, _ collection: String, filter: String, many: Bool) async throws -> Int {
        let reply = try await connected().run(["delete": .string(collection), "deletes": .array([.document([
            "q": try MongoShell.document(filter), "limit": .int32(many ? 0 : 1)
        ])])], database: database)
        try Self.checkWrites(reply)
        return reply["n"]?.int ?? 0
    }

    /// The documents matching `filter`, counted by the server.
    public func count(_ database: String, _ collection: String, filter: String, maxTimeMS: Int = 60_000) async throws -> Int {
        let reply = try await connected().run(["aggregate": .string(collection),
                                               "pipeline": .array([.document(["$match": try MongoShell.document(filter)]),
                                                                   .document(["$count": .string("n")])]),
                                               "cursor": .document([:]), "maxTimeMS": .int64(Int64(maxTimeMS))], database: database)
        return reply["cursor"]?.document?["firstBatch"]?.array?.first?.document?["n"]?.int ?? 0
    }

    public func indexes(_ database: String, _ collection: String) async throws -> [Index] {
        try await indexList(database, collection).indexes
    }

    /// The indexes with their usage and size. On a sharded collection $indexStats and $collStats answer once per
    /// shard: the counts and sizes are summed, the earliest "since" kept.
    public func indexList(_ database: String, _ collection: String) async throws -> Indexes {
        let client = try connected()
        let listed: [BSON.Document]
        do {
            listed = try await client.documents(try await client.run(["listIndexes": .string(collection)], database: database), database: database, limit: nil)
        } catch let error as MongoError where error.code == 26 {
            return Indexes(indexes: [], usageError: nil)
        }
        var usageError: String?
        let usage: [BSON.Document]
        do {
            usage = try await client.documents(try await client.run(["aggregate": .string(collection), "pipeline": .array([.document(["$indexStats": .document([:])])]),
                                                                     "cursor": .document([:])], database: database), database: database, limit: nil)
        } catch {
            usage = []
            usageError = error.localizedDescription
        }
        let storage = (try? await client.documents(try await client.run(["aggregate": .string(collection),
                                                                         "pipeline": .array([.document(["$collStats": .document(["storageStats": .document([:])])])]),
                                                                         "cursor": .document([:])], database: database), database: database, limit: nil)) ?? []
        let building = Set((try? await inProgressIndexBuilds(database, collection)) ?? [])
        return Indexes(indexes: Self.indexes(listed, usage: usage, storage: storage, building: building), usageError: usageError)
    }

    /// Index names being built on the collection, from currentOp; empty where currentOp isn't allowed.
    private func inProgressIndexBuilds(_ database: String, _ collection: String) async throws -> [String] {
        let reply = try await connected().run(["currentOp": .int32(1), "$or": .array([
            .document(["command.createIndexes": .string(collection), "ns": .document(["$regex": .string("^" + NSRegularExpression.escapedPattern(for: database) + "\\.")])]),
            .document(["msg": .document(["$regex": .string("^Index Build")]), "ns": .string("\(database).\(collection)")]),
        ])], database: "admin")
        return (reply["inprog"]?.array ?? []).flatMap { op in
            (op.document?["command"]?.document?["indexes"]?.array ?? []).compactMap { $0.document?["name"]?.stringValue }
        }
    }

    static func indexes(_ listed: [BSON.Document], usage: [BSON.Document], storage: [BSON.Document], building: Set<String>) -> [Index] {
        var sizes: [String: Int] = [:]
        for shard in storage {
            for field in shard["storageStats"]?.document?["indexSizes"]?.document?.fields ?? [] {
                sizes[field.key, default: 0] += field.value.int ?? Int(field.value.number ?? 0)
            }
        }
        return listed.map { index in
            let name = index["name"]?.stringValue ?? ""
            let accesses = usage.filter { $0["name"]?.stringValue == name }.compactMap { $0["accesses"]?.document }
            let ops = accesses.isEmpty ? nil : accesses.reduce(0) { $0 + ($1["ops"]?.number ?? 0) }
            let since = accesses.compactMap { access -> String? in
                if case .date(let ms)? = access["since"] { return BSON.isoDate(ms) }
                return access["since"]?.stringValue
            }.min()
            let fields = (index["key"]?.document?.fields ?? []).map { field in
                Index.KeyField(field: field.key, kind: field.value.stringValue ?? field.value.number.map { $0 == $0.rounded() ? String(Int($0)) : String($0) } ?? field.value.shell())
            }
            return Index(name: name, key: (index["key"] ?? .document([:])).shell(), unique: index["unique"]?.boolValue ?? false,
                         sparse: index["sparse"]?.boolValue ?? false, hidden: index["hidden"]?.boolValue ?? false,
                         expireAfterSeconds: index["expireAfterSeconds"]?.number, partial: index["partialFilterExpression"]?.shell(),
                         ops: ops, since: since, fields: fields, size: storage.isEmpty ? nil : sizes[name],
                         collation: index["collation"]?.document?["locale"]?.stringValue,
                         building: index["buildUUID"] != nil || building.contains(name))
        }
    }

    public func createIndex(_ database: String, _ collection: String, keys: String, options: String) async throws -> String {
        let key = try MongoShell.document(keys)
        var index: BSON.Document = ["key": key]
        for field in try MongoShell.document(options).document?.fields ?? [] { index[field.key] = field.value }
        if index["name"] == nil {
            // The drivers' default name: each field and its direction joined with underscores.
            index["name"] = .string((key.document?.fields ?? []).map { "\($0.key)_\($0.value.stringValue ?? $0.value.shell())" }.joined(separator: "_"))
        }
        _ = try await connected().run(["createIndexes": .string(collection), "indexes": .array([.document(index)])], database: database)
        return index["name"]?.stringValue ?? ""
    }

    public func dropIndex(_ database: String, _ collection: String, name: String) async throws {
        _ = try await connected().run(["dropIndexes": .string(collection), "index": .string(name)], database: database)
    }

    public func schema(_ database: String, _ collection: String, filter: String, sampleSize: Int) async throws -> Schema {
        let started = Date.now
        let client = try connected()
        let reply = try await client.run(["find": .string(collection), "filter": try MongoShell.document(filter), "limit": .int64(Int64(sampleSize)),
                                          "batchSize": .int64(Int64(min(sampleSize, 1000))), "maxTimeMS": .int64(60_000)], database: database)
        let documents = try await client.documents(reply, database: database, limit: sampleSize)
        let total = try? await client.run(["count": .string(collection)], database: database)["n"]?.int
        let indexes = (try? await client.documents(try await client.run(["listIndexes": .string(collection)], database: database), database: database, limit: nil)) ?? []
        let analysis = MongoSchema.analyze(documents, indexedPaths: Set(indexes.flatMap { $0["key"]?.document?.keys ?? [] }))
        return Schema(sampledDocuments: documents.count, totalDocuments: total, fields: analysis.fields, suggestions: analysis.suggestions,
                      elapsedMS: Self.milliseconds(since: started))
    }

    public func explain(_ database: String, _ collection: String, _ query: Query) async throws -> Explain {
        let started = Date.now
        var command: BSON.Document = ["find": .string(collection), "filter": try MongoShell.document(query.filter), "sort": try MongoShell.sort(query.sort),
                                      "projection": try MongoShell.document(query.project), "skip": .int64(Int64(query.skip)), "limit": .int64(Int64(query.limit))]
        if !query.collation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { command["collation"] = try MongoShell.document(query.collation) }
        let raw = try await connected().run(["explain": .document(command), "verbosity": .string("executionStats")], database: database)
        return MongoExplain.summarize(raw, elapsedMS: Self.milliseconds(since: started))
    }

    /// How the server runs an aggregation pipeline. A pipeline that writes ($out, $merge) is only planned, not run.
    public func explain(_ database: String, _ collection: String, pipeline: String) async throws -> Explain {
        let started = Date.now
        let stages = try MongoShell.pipeline(pipeline)
        let writes = stages.contains { $0.document?.keys.contains { $0 == "$out" || $0 == "$merge" } == true }
        let command: BSON.Document = ["aggregate": .string(collection), "pipeline": .array(stages), "cursor": .document([:])]
        let raw = try await connected().run(["explain": .document(command), "verbosity": .string(writes ? "queryPlanner" : "executionStats")], database: database)
        return MongoExplain.summarize(raw, elapsedMS: Self.milliseconds(since: started))
    }

    /// Drops a whole database. The page asks first; tests clean up with it.
    public func dropDatabase(_ database: String) async throws {
        _ = try await connected().run(["dropDatabase": .int32(1)], database: database)
    }

    // MARK: -

    static func shown(_ document: BSON.Document) -> BSONDocument {
        BSONDocument(ejson: document.canonicalEJSON, shell: document.shell())
    }

    /// The filter's `_id`, sent back as the page got it: canonical Extended JSON.
    static func id(_ text: String) throws -> BSON {
        guard let id = BSON.fromEJSON(text) else { throw MongoError(code: 0, message: "The document's _id isn't readable.") }
        return id
    }

    static func checkWrites(_ reply: BSON.Document) throws {
        if let first = reply["writeErrors"]?.array?.first?.document {
            throw MongoError(code: first["code"]?.int ?? 0, message: first["errmsg"]?.stringValue ?? "The write failed.")
        }
        if let concern = reply["writeConcernError"]?.document {
            throw MongoError(code: concern["code"]?.int ?? 0, message: concern["errmsg"]?.stringValue ?? "The write concern failed.")
        }
    }

    /// A query stopped by the server's time limit says so in the page's words.
    static func timed<T: Sendable>(_ maxTimeMS: Int, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as MongoError where error.code == 50 {
            throw MongoError(code: 50, message: "The query took longer than Max Time MS (\(maxTimeMS) ms).")
        }
    }

    static func milliseconds(since start: Date) -> Int { Int(Date.now.timeIntervalSince(start) * 1000) }
}

/// A number or a text, as a schema's minimum and maximum come.
public enum JSONScalar: Decodable, Sendable, CustomStringConvertible {
    case number(Double)
    case text(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let text = try? container.decode(String.self) {
            self = .text(text)
        } else {
            self = .text("")
        }
    }

    public var description: String {
        switch self {
        case .number(let value): value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .text(let text): text
        }
    }
}
