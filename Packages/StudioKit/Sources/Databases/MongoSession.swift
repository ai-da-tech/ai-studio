import Foundation

/// One MongoDB connection through the helper: what the documents, aggregation, schema, indexes and explain views
/// ask of it. Queries are written as in mongosh; the helper reads them with the extension's parser.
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

        var params: [String: HelperValue] {
            ["filter": .string(filter), "project": .string(project), "sort": .string(sort), "collation": .string(collation),
             "skip": .number(Double(skip)), "limit": .number(Double(limit)), "maxTimeMS": .number(Double(maxTimeMS))]
        }
    }

    public struct Found: Sendable {
        public let documents: [BSONDocument]
        /// Documents matching the filter; nil when counting failed.
        public let count: Int?
        /// The collection's documents, estimated.
        public let totalCount: Int?
        public let elapsedMS: Int
    }

    public struct Index: Decodable, Sendable, Hashable, Identifiable {
        public let name: String
        public let key: String
        public let unique: Bool
        public let sparse: Bool
        public let hidden: Bool
        public let expireAfterSeconds: Double?
        public let partial: String?
        public let ops: Double?
        public let since: String?
        public var id: String { name }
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

    private let helper: NodeHelper
    public private(set) var server: Server?

    /// Starts the helper; `connect` reaches the database.
    public init(helper script: URL) throws {
        helper = try NodeHelper(script: script)
    }

    public func connect(_ uri: String) async throws -> Server {
        let server: Server = try await helper.call("connect", ["uri": .string(uri)])
        self.server = server
        return server
    }

    public func close() async { await helper.stop() }

    public func databases() async throws -> [Database] {
        try await helper.call("listDatabases")
    }

    public func collections(in database: String) async throws -> [Collection] {
        try await helper.call("listCollections", ["database": .string(database)])
    }

    public func find(_ database: String, _ collection: String, _ query: Query) async throws -> Found {
        struct Answer: Decodable {
            struct Document: Decodable { let ejson: String; let shell: String }
            let documents: [Document]
            let count: Int?
            let totalCount: Int?
            let elapsedMS: Int
        }
        let answer: Answer = try await helper.call("find", query.params.merging(Self.namespace(database, collection)) { $1 })
        return Found(documents: answer.documents.map { BSONDocument(ejson: $0.ejson, shell: $0.shell) },
                     count: answer.count, totalCount: answer.totalCount, elapsedMS: answer.elapsedMS)
    }

    /// The pipeline's first `limit` documents; a pipeline with $out or $merge runs whole.
    public func aggregate(_ database: String, _ collection: String, pipeline: String, limit: Int, maxTimeMS: Int) async throws -> Found {
        struct Answer: Decodable {
            struct Document: Decodable { let ejson: String; let shell: String }
            let documents: [Document]
            let elapsedMS: Int
        }
        let params = Self.namespace(database, collection).merging(["pipeline": .string(pipeline), "limit": .number(Double(limit)), "maxTimeMS": .number(Double(maxTimeMS))]) { $1 }
        let answer: Answer = try await helper.call("aggregate", params)
        return Found(documents: answer.documents.map { BSONDocument(ejson: $0.ejson, shell: $0.shell) }, count: nil, totalCount: nil, elapsedMS: answer.elapsedMS)
    }

    /// One document or an array of them, written as in mongosh. Returns how many went in.
    public func insert(_ database: String, _ collection: String, documents: String) async throws -> Int {
        struct Answer: Decodable { let inserted: Int }
        let answer: Answer = try await helper.call("insert", Self.namespace(database, collection).merging(["documents": .string(documents)]) { $1 })
        return answer.inserted
    }

    /// Replaces the document with this `_id` (canonical Extended JSON) by `document`. True when one changed.
    public func replace(_ database: String, _ collection: String, id: String, with document: String) async throws -> Bool {
        struct Answer: Decodable { let matched: Int }
        let answer: Answer = try await helper.call("replace", Self.namespace(database, collection).merging(["id": .string(id), "document": .string(document)]) { $1 })
        return answer.matched > 0
    }

    public func delete(_ database: String, _ collection: String, id: String) async throws -> Bool {
        struct Answer: Decodable { let deleted: Int }
        let answer: Answer = try await helper.call("delete", Self.namespace(database, collection).merging(["id": .string(id)]) { $1 })
        return answer.deleted > 0
    }

    public func indexes(_ database: String, _ collection: String) async throws -> [Index] {
        try await helper.call("indexes", Self.namespace(database, collection))
    }

    public func createIndex(_ database: String, _ collection: String, keys: String, options: String) async throws -> String {
        struct Answer: Decodable { let name: String }
        let answer: Answer = try await helper.call("createIndex", Self.namespace(database, collection).merging(["keys": .string(keys), "options": .string(options)]) { $1 })
        return answer.name
    }

    public func dropIndex(_ database: String, _ collection: String, name: String) async throws {
        _ = try await helper.callRaw("dropIndex", Self.namespace(database, collection).merging(["name": .string(name)]) { $1 })
    }

    public func schema(_ database: String, _ collection: String, filter: String, sampleSize: Int) async throws -> Schema {
        try await helper.call("schema", Self.namespace(database, collection).merging(["filter": .string(filter), "sampleSize": .number(Double(sampleSize))]) { $1 })
    }

    public func explain(_ database: String, _ collection: String, _ query: Query) async throws -> Explain {
        try await helper.call("explain", query.params.merging(Self.namespace(database, collection)) { $1 })
    }

    /// Drops a whole database. The page asks first; tests clean up with it.
    public func dropDatabase(_ database: String) async throws {
        _ = try await helper.callRaw("dropDatabase", ["database": .string(database)])
    }

    private static func namespace(_ database: String, _ collection: String) -> [String: HelperValue] {
        ["database": .string(database), "collection": .string(collection)]
    }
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
