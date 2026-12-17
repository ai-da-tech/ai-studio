import Databases
import Foundation
import MCP

/// AI Studio's own MongoDB MCP server's tools, over the native driver of the Databases page: databases, collections,
/// schema, find, aggregate, count, indexes and explain; the server's status, slow operations and errors of a period;
/// inserts, updates, deletes and new indexes only when the server isn't read-only. Filters, pipelines and documents are written as in mongosh, and come back that way.
public actor MongoTools {
    let uri: String
    let readOnly: Bool
    private var session: MongoSession?

    public init(uri: String, readOnly: Bool) {
        self.uri = uri
        self.readOnly = readOnly
    }

    private static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    private static let place: [String: Value] = ["database": .object(["type": "string"]), "collection": .object(["type": "string"])]
    private static let filter = string("A query filter in mongosh syntax, such as { status: 'open', placed: { $gte: ISODate('2026-12-01') } }; all documents when empty. For a period, a date field between two ISODates: { placed: { $gte: ISODate('2026-12-17T09:00:00Z'), $lt: ISODate('2026-12-17T10:00:00Z') } }.")

    nonisolated public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        var tools = [
            Tool(name: "mongodb_list_databases", description: "The databases with their size on disk.", inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "mongodb_list_collections", description: "A database's collections and views.",
                 inputSchema: KafkaTools.schema(["database": .object(["type": "string"])], required: ["database"]), annotations: read),
            Tool(
                name: "mongodb_collection_schema",
                description: "The fields of a collection's sampled documents: their paths, how often each appears, its types and their ranges.",
                inputSchema: KafkaTools.schema(Self.place.merging([
                    "filter": Self.filter, "sample_size": .object(["type": "integer", "description": "Documents to sample, up to 1000; 100 by default."]),
                ]) { $1 }, required: ["database", "collection"]),
                annotations: read
            ),
            Tool(
                name: "mongodb_find", description: "Documents matching a filter, in mongosh's notation. For a period, filter on a date field with ISODate bounds and sort by it.",
                inputSchema: KafkaTools.schema(Self.place.merging([
                    "filter": Self.filter,
                    "projection": Self.string("Fields to return, such as { name: 1, _id: 0 }."),
                    "sort": Self.string("Such as { placed: -1 }."),
                    "skip": .object(["type": "integer"]),
                    "limit": .object(["type": "integer", "description": "Up to 100; 10 by default."]),
                ]) { $1 }, required: ["database", "collection"]),
                annotations: read
            ),
            Tool(
                name: "mongodb_aggregate",
                description: (readOnly ? "Runs an aggregation pipeline, in mongosh syntax, and returns its first documents. $out and $merge aren't allowed: this server is read-only."
                    : "Runs an aggregation pipeline, in mongosh syntax, and returns its first documents. A pipeline ending in $out or $merge writes its result and runs whole.")
                    + " For a period, start with { $match: { placed: { $gte: ISODate('2026-12-17T09:00:00Z'), $lt: ISODate('2026-12-17T10:00:00Z') } } }; "
                    + "to count by hour, { $group: { _id: { $dateTrunc: { date: '$placed', unit: 'hour' } }, n: { $sum: 1 } } }.",
                inputSchema: KafkaTools.schema(Self.place.merging([
                    "pipeline": Self.string("Such as [{ $match: { paid: true } }, { $group: { _id: '$city', total: { $sum: '$total' } } }]."),
                    "limit": .object(["type": "integer", "description": "Up to 100; 10 by default."]),
                ]) { $1 }, required: ["database", "collection", "pipeline"]),
                annotations: readOnly ? read : .init(readOnlyHint: false, destructiveHint: true, openWorldHint: true)
            ),
            Tool(name: "mongodb_count", description: "How many documents match a filter.",
                 inputSchema: KafkaTools.schema(Self.place.merging(["filter": Self.filter]) { $1 }, required: ["database", "collection"]), annotations: read),
            Tool(name: "mongodb_collection_indexes", description: "A collection's indexes: keys, options and how often each was used.",
                 inputSchema: KafkaTools.schema(Self.place, required: ["database", "collection"]), annotations: read),
            Tool(
                name: "mongodb_explain", description: "How the server runs a find: its plan's stages, keys and documents examined, time, and what could be better.",
                inputSchema: KafkaTools.schema(Self.place.merging(["filter": Self.filter, "sort": Self.string("Such as { placed: -1 }.")]) { $1 },
                                              required: ["database", "collection"]),
                annotations: read
            ),
            Tool(
                name: "mongodb_status",
                description: """
                How the server is now: version, uptime, connections, operation counters, memory, WiredTiger cache, lock queues and \
                asserts (serverStatus); a replica set's members with their state and lag; a sharded cluster's shards and balancer; \
                operations running longer than min_seconds.
                """,
                inputSchema: KafkaTools.schema(["min_seconds": .object(["type": "number", "description": "Running operations this long or longer; 5 by default."])]),
                annotations: read
            ),
            Tool(
                name: "mongodb_slow_queries",
                description: """
                The slow operations of a period, grouped by namespace, command and query shape with calls, total, mean and longest \
                time, documents and keys examined and the plan: the server log's "Slow query" lines it keeps in memory, a database's \
                system.profile when profiling is on there, and operations running now longer than min_ms.
                """,
                inputSchema: KafkaTools.schema(ToolPeriod.schema().merging([
                    "min_ms": .object(["type": "number", "description": "Only operations that took this long; 100 by default, as slowms."]),
                    "database": .object(["type": "string", "description": "Read this database's system.profile too."]),
                    "limit": .object(["type": "integer", "description": "Kinds of operations per source, up to 100; 20 by default."]),
                    "order": .object(["type": "string", "enum": ["total", "mean", "max", "calls"], "description": "By total time (default), mean, longest or calls."]),
                ]) { $1 }),
                annotations: read
            ),
            Tool(
                name: "mongodb_errors",
                description: """
                The server log's errors and fatal entries of a period (warnings too when asked), grouped by the log's id and \
                message with counts and first and last time, and serverStatus' asserts since start.
                """,
                inputSchema: KafkaTools.schema(ToolPeriod.schema().merging([
                    "limit": .object(["type": "integer", "description": "Kinds of entries, up to 100; 20 by default."]),
                    "warnings": .object(["type": "boolean", "description": "Warnings as well."]),
                ]) { $1 }),
                annotations: read
            ),
        ]
        if !readOnly {
            let write = Tool.Annotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
            tools += [
                Tool(name: "mongodb_insert", description: "Inserts one document or an array of them, in mongosh syntax; an _id is added where missing.",
                     inputSchema: KafkaTools.schema(Self.place.merging(["documents": Self.string("Such as { name: 'Ann', born: ISODate('1990-05-01') } or [{…}, {…}].")]) { $1 },
                                                   required: ["database", "collection", "documents"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)),
                Tool(name: "mongodb_update", description: "Updates the documents matching a filter with update operators or a pipeline: the first match, or all with many.",
                     inputSchema: KafkaTools.schema(Self.place.merging([
                        "filter": Self.filter, "update": Self.string("Such as { $set: { paid: true } } or a pipeline [{ $set: … }]."),
                        "many": .object(["type": "boolean", "description": "All matches; only the first otherwise."]),
                        "upsert": .object(["type": "boolean", "description": "Insert one when nothing matches."]),
                     ]) { $1 }, required: ["database", "collection", "filter", "update"]),
                     annotations: write),
                Tool(name: "mongodb_delete", description: "Deletes the documents matching a filter: the first match, or all with many. An empty filter is refused.",
                     inputSchema: KafkaTools.schema(Self.place.merging(["filter": Self.filter, "many": .object(["type": "boolean"])]) { $1 },
                                                   required: ["database", "collection", "filter"]),
                     annotations: write),
                Tool(name: "mongodb_create_index", description: "Creates an index; its name follows the drivers' default unless given in options.",
                     inputSchema: KafkaTools.schema(Self.place.merging([
                        "keys": Self.string("Such as { city: 1, placed: -1 }."), "options": Self.string("Such as { unique: true, name: 'by_city' }."),
                     ]) { $1 }, required: ["database", "collection", "keys"]),
                     annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true)),
            ]
        }
        return tools
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let text = try ToolOutput.text(answer)
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func connected() async throws -> MongoSession {
        if let session { return session }
        let session = MongoSession()
        _ = try await session.connect(uri)
        self.session = session
        return session
    }

    /// The server's state, read with commands that only read.
    private func health(_ session: MongoSession) async -> MongoHealth {
        MongoHealth(topology: await session.server?.topology ?? "standalone") { command, database in
            try await session.diagnostic(command, database: database)
        }
    }

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        // A filter, pipeline or document comes as mongosh text; one sent as JSON instead is read as its JSON text,
        // which mongosh's syntax takes too — never dropped, which would match every document.
        func text(_ key: String) -> String {
            guard let value = arguments[key] else { return "" }
            if let string = value.stringValue { return string }
            switch value {
            case .object, .array:
                return (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            default:
                return ""
            }
        }
        func required(_ key: String) throws -> String {
            let value = text(key)
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }
        func integer(_ key: String) -> Int? { arguments[key]?.intValue ?? arguments[key]?.doubleValue.map { Int($0) } }
        func flag(_ key: String) -> Bool { arguments[key]?.boolValue ?? false }
        let session = try await connected()

        switch name {
        case "mongodb_list_databases":
            return try await session.databases().map { ["name": $0.name, "size_on_disk": $0.sizeOnDisk ?? NSNull()] as [String: Any] }
        case "mongodb_list_collections":
            return try await session.collections(in: try required("database")).map { ["name": $0.name, "type": $0.type ?? "collection"] }
        case "mongodb_collection_schema":
            let schema = try await session.schema(try required("database"), try required("collection"), filter: text("filter"),
                                                  sampleSize: min(1000, max(1, integer("sample_size") ?? 100)))
            func fields(_ list: [MongoSession.Schema.Field]) -> [[String: Any]] {
                list.map { field in
                    ["path": field.path, "present": Self.percent(field.probability), "types": field.types.map { type in
                        var entry: [String: Any] = ["type": type.name, "share": Self.percent(type.probability)]
                        if let min = type.min { entry["min"] = min.description }
                        if let max = type.max { entry["max"] = max.description }
                        if let nested = type.fields, !nested.isEmpty { entry["fields"] = fields(nested) }
                        return entry
                    }] as [String: Any]
                }
            }
            return ["sampled": schema.sampledDocuments, "total": schema.totalDocuments ?? NSNull(), "fields": fields(schema.fields), "suggestions": schema.suggestions] as [String: Any]
        case "mongodb_find":
            var query = MongoSession.Query()
            query.filter = text("filter")
            query.project = text("projection")
            query.sort = text("sort")
            query.skip = max(0, integer("skip") ?? 0)
            query.limit = min(100, max(1, integer("limit") ?? 10))
            let found = try await session.find(try required("database"), try required("collection"), query)
            return Self.documents(found.documents, matched: found.count)
        case "mongodb_aggregate":
            let pipeline = try required("pipeline")
            if readOnly, try MongoShell.pipeline(pipeline).contains(where: { $0.document?["$out"] != nil || $0.document?["$merge"] != nil }) {
                throw KafkaTools.Problem("This server is read-only: $out and $merge aren't allowed.")
            }
            let found = try await session.aggregate(try required("database"), try required("collection"), pipeline: pipeline,
                                                    limit: min(100, max(1, integer("limit") ?? 10)), maxTimeMS: 60_000)
            return Self.documents(found.documents, matched: nil)
        case "mongodb_count":
            return ["count": try await session.count(try required("database"), try required("collection"), filter: text("filter"))]
        case "mongodb_collection_indexes":
            return try await session.indexes(try required("database"), try required("collection")).map { index in
                var entry: [String: Any] = ["name": index.name, "key": index.key, "unique": index.unique]
                if index.sparse { entry["sparse"] = true }
                if index.hidden { entry["hidden"] = true }
                if let ttl = index.expireAfterSeconds { entry["expire_after_seconds"] = ttl }
                if let partial = index.partial { entry["partial_filter"] = partial }
                if let ops = index.ops { entry["uses"] = Int(ops) }
                if let since = index.since { entry["uses_since"] = since }
                if let size = index.size { entry["size_bytes"] = size }
                if index.type != "regular" { entry["type"] = index.type }
                if index.building { entry["building"] = true }
                return entry
            }
        case "mongodb_explain":
            var query = MongoSession.Query()
            query.filter = text("filter")
            query.sort = text("sort")
            query.limit = 0
            let explain = try await session.explain(try required("database"), try required("collection"), query)
            func stages(_ nodes: [MongoSession.Explain.Node]) -> [[String: Any]] {
                nodes.map { ["stage": $0.stage, "details": $0.details, "inputs": stages($0.children)] as [String: Any] }
            }
            var answer: [String: Any] = ["plan": stages(explain.tree), "insights": explain.insights]
            if let stats = explain.executionStats {
                answer["returned"] = stats.nReturned ?? NSNull()
                answer["keys_examined"] = stats.totalKeysExamined ?? NSNull()
                answer["documents_examined"] = stats.totalDocsExamined ?? NSNull()
                answer["time_ms"] = stats.executionTimeMillis ?? NSNull()
            }
            return answer
        case "mongodb_status":
            return await health(session).status(minSeconds: max(0, HealthShape.double(arguments["min_seconds"]) ?? 5))
        case "mongodb_slow_queries":
            let period = try ToolPeriod.parse(arguments)
            return await health(session).slowQueries(period, try HealthShape.options(arguments, minMS: 100), database: arguments["database"]?.stringValue)
        case "mongodb_errors":
            let period = try ToolPeriod.parse(arguments)
            return await health(session).errors(period, limit: min(100, max(1, integer("limit") ?? 20)), warnings: flag("warnings"))
        case "mongodb_insert" where !readOnly:
            return ["inserted": try await session.insert(try required("database"), try required("collection"), documents: try required("documents"))]
        case "mongodb_update" where !readOnly:
            let result = try await session.update(try required("database"), try required("collection"), filter: try required("filter"),
                                                  update: try required("update"), many: flag("many"), upsert: flag("upsert"))
            return ["matched": result.matched, "modified": result.modified, "upserted_id": result.upserted ?? NSNull()] as [String: Any]
        case "mongodb_delete" where !readOnly:
            let filter = try required("filter")
            if (try MongoShell.document(filter)).document?.isEmpty != false {
                throw KafkaTools.Problem("An empty filter would delete every document; give one that picks them.")
            }
            return ["deleted": try await session.delete(try required("database"), try required("collection"), filter: filter, many: flag("many"))]
        case "mongodb_create_index" where !readOnly:
            return ["name": try await session.createIndex(try required("database"), try required("collection"), keys: try required("keys"), options: text("options"))]
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    static func percent(_ share: Double) -> String {
        "\(Int((share * 100).rounded()))%"
    }

    /// Documents as mongosh prints them, which agents read and write back as they are.
    static func documents(_ documents: [BSONDocument], matched: Int?) -> String {
        var head = "\(documents.count) document\(documents.count == 1 ? "" : "s")"
        if let matched, matched != documents.count { head += " of \(matched) matching" }
        return ([head] + documents.map(\.shell)).joined(separator: "\n")
    }

    public func close() async {
        await session?.close()
        session = nil
    }
}
