import Foundation

/// A find or a pipeline run on a collection, as the mongo-compass extension keeps them: the recent ones by
/// themselves, the saved ones under a name the user gave.
public struct MongoQueryRecord: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable { case find, aggregate }

    public var id = UUID()
    public var kind: Kind
    public var connection: String
    public var database: String
    public var collection: String
    // A find's query bar; Skip isn't kept, it is where the pages were.
    public var filter = ""
    public var project = ""
    public var sort = ""
    public var collation = ""
    public var limit = 20
    /// An aggregation's pipeline, as written.
    public var pipeline = ""
    /// The saved one's name; nil for a recent one.
    public var name: String?
    public var date = Date.now
    /// What it came to the last time: documents matched or returned, and how long it took.
    public var count: Int?
    public var elapsedMS: Int?

    public init(kind: Kind, connection: String, database: String, collection: String) {
        self.kind = kind
        self.connection = connection
        self.database = database
        self.collection = collection
    }

    public init(find query: MongoSession.Query, connection: String, database: String, collection: String) {
        self.init(kind: .find, connection: connection, database: database, collection: collection)
        filter = query.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        project = query.project.trimmingCharacters(in: .whitespacesAndNewlines)
        sort = query.sort.trimmingCharacters(in: .whitespacesAndNewlines)
        collation = query.collation.trimmingCharacters(in: .whitespacesAndNewlines)
        limit = query.limit
    }

    public init(pipeline: String, connection: String, database: String, collection: String) {
        self.init(kind: .aggregate, connection: connection, database: database, collection: collection)
        self.pipeline = pipeline.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The query bar it fills, Max Time kept from `base`.
    public func query(keeping base: MongoSession.Query) -> MongoSession.Query {
        var query = base
        query.filter = filter
        query.project = project
        query.sort = sort
        query.collation = collation
        query.limit = limit
        query.skip = 0
        return query
    }

    /// A find with nothing in its bar: what a collection opens with, not worth keeping.
    public var isEmpty: Bool {
        kind == .find ? filter.isEmpty && project.isEmpty && sort.isEmpty && collation.isEmpty : pipeline.isEmpty
    }

    /// Whether `other` asks the same of the same collection (names, dates, results and spacing aside).
    public func asksTheSame(as other: MongoQueryRecord) -> Bool {
        kind == other.kind && connection == other.connection && database == other.database && collection == other.collection
            && Self.squeezed(filter) == Self.squeezed(other.filter) && Self.squeezed(project) == Self.squeezed(other.project)
            && Self.squeezed(sort) == Self.squeezed(other.sort) && Self.squeezed(collation) == Self.squeezed(other.collation)
            && limit == other.limit && Self.squeezed(pipeline) == Self.squeezed(other.pipeline)
    }

    public func belongs(to connection: String, _ database: String, _ collection: String) -> Bool {
        self.connection == connection && self.database == database && self.collection == collection
    }

    /// One line for a list: the filter (or the pipeline's stages) with the rest after it.
    public var summary: String {
        switch kind {
        case .find:
            var parts = [filter.isEmpty ? "{}" : Self.squeezed(filter)]
            if !project.isEmpty { parts.append("project " + Self.squeezed(project)) }
            if !sort.isEmpty { parts.append("sort " + Self.squeezed(sort)) }
            if !collation.isEmpty { parts.append("collation " + Self.squeezed(collation)) }
            return parts.joined(separator: " · ")
        case .aggregate:
            return Self.squeezed(pipeline)
        }
    }

    /// Whitespace runs as one space.
    static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The recent and saved queries of every MongoDB connection, kept in one JSON file.
public struct MongoQueryLibrary: Codable, Sendable, Equatable {
    /// Newest first.
    public var recent: [MongoQueryRecord] = []
    /// In the order they were saved.
    public var saved: [MongoQueryRecord] = []

    public static let recentLimit = 300

    public init() {}

    /// A query that ran: first among the recent ones, the same one from before taken out. A find with an empty
    /// bar isn't kept. A saved one that asks the same gets its result.
    public mutating func remember(_ record: MongoQueryRecord) {
        guard !record.isEmpty else { return }
        var record = record
        record.name = nil
        recent.removeAll { $0.asksTheSame(as: record) }
        recent.insert(record, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast(recent.count - Self.recentLimit) }
        for index in saved.indices where saved[index].asksTheSame(as: record) {
            saved[index].count = record.count
            saved[index].elapsedMS = record.elapsedMS
            saved[index].date = record.date
        }
    }

    /// Saves the query under `name`; one already saved that asks the same is renamed instead.
    @discardableResult
    public mutating func save(_ record: MongoQueryRecord, as name: String) -> MongoQueryRecord {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = saved.firstIndex(where: { $0.asksTheSame(as: record) }) {
            saved[index].name = name
            return saved[index]
        }
        var copy = record
        copy.id = UUID()
        copy.name = name
        saved.append(copy)
        return copy
    }

    public mutating func rename(_ id: MongoQueryRecord.ID, to name: String) {
        guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public mutating func forget(_ id: MongoQueryRecord.ID) {
        recent.removeAll { $0.id == id }
        saved.removeAll { $0.id == id }
    }

    /// The recent ones of a collection go, of `kind`.
    public mutating func clearRecent(_ connection: String, _ database: String, _ collection: String, kind: MongoQueryRecord.Kind) {
        recent.removeAll { $0.kind == kind && $0.belongs(to: connection, database, collection) }
    }

    public func recent(_ connection: String, _ database: String, _ collection: String, kind: MongoQueryRecord.Kind) -> [MongoQueryRecord] {
        recent.filter { $0.kind == kind && $0.belongs(to: connection, database, collection) }
    }

    public func saved(_ connection: String, _ database: String, _ collection: String, kind: MongoQueryRecord.Kind) -> [MongoQueryRecord] {
        saved.filter { $0.kind == kind && $0.belongs(to: connection, database, collection) }
    }

    /// Whether a query asking the same as `record` is saved.
    public func isSaved(_ record: MongoQueryRecord) -> Bool {
        saved.contains { $0.asksTheSame(as: record) }
    }

    // MARK: The file

    public static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/mongo-queries.json")
    }

    /// The library in `file`; empty when there is none or it can't be read.
    public static func load(from file: URL = defaultFile) -> MongoQueryLibrary {
        guard let data = try? Data(contentsOf: file) else { return MongoQueryLibrary() }
        let decoder = JSONDecoder()
        return (try? decoder.decode(MongoQueryLibrary.self, from: data)) ?? MongoQueryLibrary()
    }

    /// Writes it to `file`, readable by the user alone: queries can hold values from the data.
    public func write(to file: URL = defaultFile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
    }
}
