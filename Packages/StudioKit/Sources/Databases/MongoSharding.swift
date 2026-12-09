import Foundation

/// A sharded cluster managed as the mongo-compass extension's cluster commands manage it: the balancer (started,
/// stopped, its window), the sharded collections (key, chunks and data per shard, balancing on or off; sharded,
/// resharded, the key refined, unsharded, moved, a key analysed), the shards (added, removed while they drain,
/// zones) and each database's primary shard (moved). Everything runs through the mongos.
extension MongoSession {
    public struct Shard: Sendable, Identifiable, Equatable {
        public var name: String
        public var host: String
        public var draining: Bool
        public var zones: [String]
        public var ownedBytes: Double = 0
        public var ownedDocuments: Double = 0
        /// Databases whose unsharded collections live here.
        public var primaryOf: [String] = []

        public var id: String { name }
    }

    public struct ShardedCollection: Sendable, Identifiable, Equatable {
        public var namespace: String
        /// Nil for an unsharded collection the cluster tracks (moved with moveCollection).
        public var key: BSON.Document?
        public var unique: Bool
        public var balancing: Bool
        /// config.collections' uuid, which its chunks carry.
        public var uuid: Data?
        /// Chunks per shard.
        public var chunks: [String: Int] = [:]
        /// Bytes and documents each shard owns.
        public var owned: [String: (bytes: Double, documents: Double)] = [:]

        public var id: String { namespace }
        public var keyText: String { key.map { BSON.document($0).shell(width: 10_000) } ?? "—" }
        public var totalChunks: Int { chunks.values.reduce(0, +) }
        public var totalBytes: Double { owned.values.reduce(0) { $0 + $1.bytes } }
        public var totalDocuments: Double { owned.values.reduce(0) { $0 + $1.documents } }
        public var database: String { String(namespace.prefix { $0 != "." }) }
        public var collection: String { String(namespace.drop { $0 != "." }.dropFirst()) }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.namespace == rhs.namespace && lhs.key == rhs.key && lhs.unique == rhs.unique && lhs.balancing == rhs.balancing
                && lhs.chunks == rhs.chunks && lhs.owned.mapValues { [$0.bytes, $0.documents] } == rhs.owned.mapValues { [$0.bytes, $0.documents] }
        }
    }

    public struct ShardedDatabase: Sendable, Identifiable, Equatable {
        public var name: String
        public var primary: String
        public var id: String { name }
    }

    public struct Balancer: Sendable, Equatable {
        /// "full" when it balances, "off" when stopped.
        public var mode: String
        /// In a round right now.
        public var running: Bool
        /// When it may run, "HH:MM" to "HH:MM" in the config servers' time; nil for always.
        public var window: (start: String, stop: String)?

        public var isOn: Bool { mode != "off" }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mode == rhs.mode && lhs.running == rhs.running && lhs.window?.start == rhs.window?.start && lhs.window?.stop == rhs.window?.stop
        }
    }

    public struct Sharding: Sendable, Equatable {
        public var shards: [Shard] = []
        public var collections: [ShardedCollection] = []
        public var databases: [ShardedDatabase] = []
        public var balancer = Balancer(mode: "full", running: false)
        /// Ranges of collections' keys kept on a zone's shards.
        public var zoneRanges: [ZoneRange] = []
        public var zones: [String] { Array(Set(shards.flatMap(\.zones) + zoneRanges.map(\.zone))).sorted() }
    }

    /// A range of a collection's shard key that the balancer keeps on the shards of a zone (config.tags).
    public struct ZoneRange: Sendable, Equatable, Identifiable {
        public var namespace: String
        public var zone: String
        public var min: BSON.Document
        public var max: BSON.Document
        public var id: String { namespace + " " + BSON.document(min).shell(width: 10_000) }
        public var minText: String { BSON.document(min).shell(width: 10_000) }
        public var maxText: String { BSON.document(max).shell(width: 10_000) }
        public var rangeText: String { MongoSession.boundValues(min) + " → " + MongoSession.boundValues(max) }
    }

    /// A chunk of a sharded collection: its key range and the shard holding it.
    public struct Chunk: Sendable, Equatable, Identifiable {
        public var min: BSON.Document
        public var max: BSON.Document
        public var shard: String
        public var jumbo = false
        public var id: String { minText }
        public var minText: String { BSON.document(min).shell(width: 10_000) }
        public var maxText: String { BSON.document(max).shell(width: 10_000) }
        public var rangeText: String { MongoSession.boundValues(min) + " → " + MongoSession.boundValues(max) }
    }

    public func sharding() async throws -> Sharding {
        let client = try connected()
        var sharding = Sharding()
        let shards = try await client.run(["listShards": .int32(1)], database: "admin")["shards"]?.array?.compactMap(\.document) ?? []
        sharding.shards = shards.map { shard in
            Shard(name: shard["_id"]?.stringValue ?? "?", host: shard["host"]?.stringValue ?? "", draining: shard["draining"]?.boolValue == true,
                  zones: (shard["tags"]?.array ?? []).compactMap(\.stringValue))
        }

        let databases = try await client.documents(try await client.run(["find": .string("databases"), "sort": .document(["_id": .int32(1)])], database: "config"),
                                                   database: "config", limit: nil)
        sharding.databases = databases.compactMap { document in
            guard let name = document["_id"]?.stringValue, let primary = document["primary"]?.stringValue else { return nil }
            return ShardedDatabase(name: name, primary: primary)
        }
        for index in sharding.shards.indices {
            sharding.shards[index].primaryOf = sharding.databases.filter { $0.primary == sharding.shards[index].name }.map(\.name)
        }

        // Collections, then their chunks per shard by uuid, then what each shard owns.
        let collections = try await client.documents(try await client.run(["find": .string("collections"), "sort": .document(["_id": .int32(1)])], database: "config"),
                                                     database: "config", limit: nil)
        var byUUID: [String: Int] = [:]
        for document in collections {
            guard let namespace = document["_id"]?.stringValue, !namespace.hasPrefix("config.") else { continue }
            let unsplittable = document["unsplittable"]?.boolValue == true
            var uuid: Data?
            if case .binary(_, let data)? = document["uuid"] {
                byUUID[BSON.hex(data)] = sharding.collections.count
                uuid = data
            }
            sharding.collections.append(ShardedCollection(namespace: namespace, key: unsplittable ? nil : document["key"]?.document,
                                                          unique: document["unique"]?.boolValue == true, balancing: document["noBalance"]?.boolValue != true,
                                                          uuid: uuid))
        }
        let chunkGroups = try? await client.documents(try await client.run([
            "aggregate": .string("chunks"),
            "pipeline": .array([.document(["$group": .document(["_id": .document(["uuid": .string("$uuid"), "shard": .string("$shard")]), "n": .document(["$sum": .int32(1)])])])]),
            "cursor": .document([:]),
        ], database: "config"), database: "config", limit: nil)
        for group in chunkGroups ?? [] {
            guard let id = group["_id"]?.document, case .binary(_, let data)? = id["uuid"], let shard = id["shard"]?.stringValue,
                  let index = byUUID[BSON.hex(data)] else { continue }
            sharding.collections[index].chunks[shard] = group["n"]?.int ?? 0
        }
        if let distribution = try? await client.documents(try await client.run([
            "aggregate": .int32(1), "pipeline": .array([.document(["$shardedDataDistribution": .document([:])])]), "cursor": .document([:]),
        ], database: "admin"), database: "admin", limit: nil) {
            for entry in distribution {
                guard let namespace = entry["ns"]?.stringValue, let index = sharding.collections.firstIndex(where: { $0.namespace == namespace }) else { continue }
                for shard in entry["shards"]?.array?.compactMap(\.document) ?? [] {
                    guard let name = shard["shardName"]?.stringValue else { continue }
                    let bytes = shard["ownedSizeBytes"]?.number ?? 0, documents = shard["numOwnedDocuments"]?.number ?? 0
                    sharding.collections[index].owned[name] = (bytes, documents)
                    if let shardIndex = sharding.shards.firstIndex(where: { $0.name == name }) {
                        sharding.shards[shardIndex].ownedBytes += bytes
                        sharding.shards[shardIndex].ownedDocuments += documents
                    }
                }
            }
        }

        if let tags = try? await client.documents(try await client.run(["find": .string("tags"), "sort": .document(["ns": .int32(1), "min": .int32(1)])], database: "config"),
                                                  database: "config", limit: nil) {
            sharding.zoneRanges = tags.compactMap { tag in
                guard let namespace = tag["ns"]?.stringValue, let zone = tag["tag"]?.stringValue, let min = tag["min"]?.document, let max = tag["max"]?.document else { return nil }
                return ZoneRange(namespace: namespace, zone: zone, min: min, max: max)
            }
        }

        let status = try await client.run(["balancerStatus": .int32(1)], database: "admin")
        sharding.balancer = Balancer(mode: status["mode"]?.stringValue ?? "full", running: status["inBalancerRound"]?.boolValue == true)
        let settings = try? await client.documents(try await client.run(["find": .string("settings"), "filter": .document(["_id": .string("balancer")])], database: "config"),
                                                   database: "config", limit: 1)
        if let window = settings?.first?["activeWindow"]?.document, let start = window["start"]?.stringValue, let stop = window["stop"]?.stringValue {
            sharding.balancer.window = (start, stop)
        }
        return sharding
    }

    // MARK: Balancer

    public func setBalancer(running: Bool) async throws {
        _ = try await connected().run([running ? "balancerStart" : "balancerStop": .int32(1)], database: "admin")
    }

    /// `HH:MM`, as the balancer's activeWindow wants it.
    public static func isWindowTime(_ text: String) -> Bool {
        text.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil
    }

    /// The hours the balancer may run in; nil lets it run at any time.
    public func setBalancerWindow(_ window: (start: String, stop: String)?) async throws {
        let change: BSON.Document = if let window {
            ["$set": .document(["activeWindow": .document(["start": .string(window.start), "stop": .string(window.stop)])])]
        } else {
            ["$unset": .document(["activeWindow": .string("")])]
        }
        try await configUpdate("settings", ["_id": .string("balancer")], change, upsert: window != nil)
    }

    /// The balancer moves this collection's chunks, or leaves them where they are.
    public func setBalancing(_ namespace: String, enabled: Bool) async throws {
        try await configUpdate("collections", ["_id": .string(namespace)],
                               enabled ? ["$unset": .document(["noBalance": .string("")])] : ["$set": .document(["noBalance": .bool(true)])], upsert: false)
    }

    private func configUpdate(_ collection: String, _ filter: BSON.Document, _ change: BSON.Document, upsert: Bool) async throws {
        _ = try await connected().run([
            "update": .string(collection),
            "updates": .array([.document(["q": .document(filter), "u": .document(change), "upsert": .bool(upsert)])]),
            "writeConcern": .document(["w": .string("majority")]),
        ], database: "config")
    }

    // MARK: Collections

    /// `{ city: 1 }`, `{ _id: "hashed" }` or the shorthand `city`.
    static func shardKey(_ text: String) throws -> BSON {
        let key = try MongoShell.sort(text)
        guard let document = key.document, !document.isEmpty else {
            throw MongoShell.ParseError(message: String(localized: "Type the shard key, as { field: 1 } or { field: \"hashed\" }."))
        }
        return key
    }

    public func shardCollection(_ namespace: String, key: String, unique: Bool) async throws {
        var command: BSON.Document = ["shardCollection": .string(namespace), "key": try Self.shardKey(key)]
        if unique { command["unique"] = .bool(true) }
        _ = try await connected().run(command, database: "admin")
    }

    /// The whole collection copied under a new key; it takes as long as the data does.
    public func reshardCollection(_ namespace: String, key: String) async throws {
        _ = try await connected().run(["reshardCollection": .string(namespace), "key": try Self.shardKey(key)], database: "admin")
    }

    /// The key made longer by fields after the current ones; an index on the new key must exist.
    public func refineShardKey(_ namespace: String, key: String) async throws {
        _ = try await connected().run(["refineCollectionShardKey": .string(namespace), "key": try Self.shardKey(key)], database: "admin")
    }

    /// The collection made unsharded again, its data gathered on one shard (MongoDB 8).
    public func unshardCollection(_ namespace: String, to shard: String?) async throws {
        var command: BSON.Document = ["unshardCollection": .string(namespace)]
        if let shard { command["toShard"] = .string(shard) }
        _ = try await connected().run(command, database: "admin")
    }

    /// An unsharded collection moved to another shard (MongoDB 8).
    public func moveCollection(_ namespace: String, to shard: String) async throws {
        _ = try await connected().run(["moveCollection": .string(namespace), "toShard": .string(shard)], database: "admin")
    }

    public struct ShardKeyAnalysis: Sendable, Equatable {
        public var documents: Int?
        public var distinctValues: Int?
        public var unique: Bool?
        /// "monotonic", "not monotonic" or "unknown".
        public var monotonicity: String?
        public var averageDocumentBytes: Int?
        /// The most frequent values and how many documents have each.
        public var mostCommon: [(value: String, count: Int)] = []

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.documents == rhs.documents && lhs.distinctValues == rhs.distinctValues && lhs.unique == rhs.unique && lhs.monotonicity == rhs.monotonicity
                && lhs.averageDocumentBytes == rhs.averageDocumentBytes && lhs.mostCommon.map(\.value) == rhs.mostCommon.map(\.value)
                && lhs.mostCommon.map(\.count) == rhs.mostCommon.map(\.count)
        }
    }

    /// How a key would spread the collection (MongoDB 7): its cardinality, frequency and monotonicity. An index
    /// beginning with the key must exist.
    public func analyzeShardKey(_ namespace: String, key: String) async throws -> ShardKeyAnalysis {
        let reply = try await connected().run(["analyzeShardKey": .string(namespace), "key": try Self.shardKey(key),
                                               "keyCharacteristics": .bool(true), "readWriteDistribution": .bool(false)], database: "admin")
        return Self.shardKeyAnalysis(reply)
    }

    static func shardKeyAnalysis(_ reply: BSON.Document) -> ShardKeyAnalysis {
        let key = reply["keyCharacteristics"]?.document ?? [:]
        return ShardKeyAnalysis(documents: key["numDocsTotal"]?.int, distinctValues: key["numDistinctValues"]?.int, unique: key["isUnique"]?.boolValue,
                                monotonicity: key["monotonicity"]?.document?["type"]?.stringValue, averageDocumentBytes: key["avgDocSizeBytes"]?.int,
                                mostCommon: (key["mostCommonValues"]?.array ?? []).compactMap { item in
                                    guard let item = item.document, let value = item["value"] else { return nil }
                                    return (BSON.document(value.document ?? ["": value]).shell(width: 10_000), item["frequency"]?.int ?? 0)
                                })
    }

    // MARK: Resharding under way

    /// A reshard, unshard or move of a collection running on the cluster, as its shards report it.
    public struct Resharding: Sendable, Identifiable, Equatable {
        /// "reshardCollection", "unshardCollection" or "moveCollection".
        public var kind: String
        public var namespace: String
        public var id: String
        /// The recipients' states: cloning, applying, done…
        public var states: [String]
        public var documentsCopied: Double
        public var documentsToCopy: Double
        public var elapsedSeconds: Int
        public var remainingSeconds: Int?

        public var fraction: Double? { documentsToCopy > 0 ? min(documentsCopied / documentsToCopy, 1) : nil }
    }

    public func reshardings() async throws -> [Resharding] {
        let client = try connected()
        let reply = try await client.run([
            "aggregate": .int32(1),
            "pipeline": .array([.document(["$currentOp": .document(["allUsers": .bool(true), "localOps": .bool(false)])]),
                                .document(["$match": .document(["desc": .regex(pattern: "^ReshardingMetrics(Recipient|Donor)Service ", options: "")])])]),
            "cursor": .document([:]),
        ], database: "admin")
        return Self.reshardings(try await client.documents(reply, database: "admin", limit: nil))
    }

    static func reshardings(_ operations: [BSON.Document]) -> [Resharding] {
        var found: [String: Resharding] = [:]
        var order: [String] = []
        for operation in operations {
            guard let desc = operation["desc"]?.stringValue, let id = desc.split(separator: " ").last.map(String.init) else { continue }
            let recipient = desc.contains("Recipient")
            var entry = found[id] ?? Resharding(kind: operation["provenance"]?.stringValue ?? "reshardCollection", namespace: operation["ns"]?.stringValue ?? "",
                                                id: id, states: [], documentsCopied: 0, documentsToCopy: 0, elapsedSeconds: 0)
            if found[id] == nil { order.append(id) }
            entry.elapsedSeconds = max(entry.elapsedSeconds, operation["totalOperationTimeElapsedSecs"]?.int ?? 0)
            if recipient {
                if let state = operation["recipientState"]?.stringValue { entry.states.append(state) }
                entry.documentsCopied += operation["documentsCopied"]?.number ?? 0
                entry.documentsToCopy += operation["approxDocumentsToCopy"]?.number ?? 0
                if let remaining = operation["remainingOperationTimeEstimatedSecs"]?.int { entry.remainingSeconds = max(entry.remainingSeconds ?? 0, remaining) }
            }
            found[id] = entry
        }
        return order.compactMap { found[$0] }
    }

    /// Stops a reshard, unshard or move; the collection stays as it was.
    public func abort(_ resharding: Resharding) async throws {
        let command = switch resharding.kind {
        case "unshardCollection": "abortUnshardCollection"
        case "moveCollection": "abortMoveCollection"
        default: "abortReshardCollection"
        }
        _ = try await connected().run([command: .string(resharding.namespace)], database: "admin")
    }


    // MARK: Shards and databases

    /// A database's unsharded collections moved to another shard.
    public func movePrimary(_ database: String, to shard: String) async throws {
        _ = try await connected().run(["movePrimary": .string(database), "to": .string(shard)], database: "admin")
    }

    /// `rs/host:port,…`, the replica set of the new shard.
    public func addShard(_ connection: String, name: String?) async throws {
        var command: BSON.Document = ["addShard": .string(connection)]
        if let name, !name.isEmpty { command["name"] = .string(name) }
        _ = try await connected().run(command, database: "admin")
    }

    public struct ShardRemoval: Sendable, Equatable {
        /// "started", "ongoing" or "completed".
        public var state: String
        public var remainingChunks: Int?
        /// Databases whose primary is still the shard: they must be moved (movePrimary) before it can go.
        public var databasesToMove: [String] = []
    }

    /// Starts draining a shard, or says how far it has got; a shard goes once it holds nothing.
    public func removeShard(_ shard: String) async throws -> ShardRemoval {
        let reply = try await connected().run(["removeShard": .string(shard)], database: "admin")
        return Self.shardRemoval(reply)
    }

    static func shardRemoval(_ reply: BSON.Document) -> ShardRemoval {
        ShardRemoval(state: reply["state"]?.stringValue ?? "?", remainingChunks: reply["remaining"]?.document?["chunks"]?.int,
                     databasesToMove: (reply["dbsToMove"]?.array ?? []).compactMap(\.stringValue))
    }

    public func addShard(_ shard: String, toZone zone: String) async throws {
        _ = try await connected().run(["addShardToZone": .string(shard), "zone": .string(zone)], database: "admin")
    }

    public func removeShard(_ shard: String, fromZone zone: String) async throws {
        _ = try await connected().run(["removeShardFromZone": .string(shard), "zone": .string(zone)], database: "admin")
    }

    // MARK: Zone ranges and chunks

    /// Keeps `min`..<`max` of the collection's key on the zone's shards; nil removes the range (it must be given
    /// exactly as it was made).
    public func updateZoneRange(_ namespace: String, min: BSON.Document, max: BSON.Document, zone: String?) async throws {
        _ = try await connected().run(["updateZoneKeyRange": .string(namespace), "min": .document(min), "max": .document(max),
                                       "zone": zone.map(BSON.string) ?? .null], database: "admin")
    }

    /// A range's bound from mongosh text, its fields those of the key in the key's order: `{ region: "EU", _id: MinKey }`.
    public static func keyBound(_ text: String, key: BSON.Document) throws -> BSON.Document {
        guard case .document(let bound) = try MongoShell.document(text) else {
            throw MongoError(code: 0, message: String(localized: "A bound is a document of the key's fields."))
        }
        let fields = key.keys
        guard Set(bound.keys) == Set(fields), bound.keys.count == fields.count else {
            throw MongoError(code: 0, message: String(localized: "A bound names each field of the key: \(fields.joined(separator: ", "))."))
        }
        return BSON.Document(fields.map { ($0, bound[$0]!) })
    }

    /// A bound shown by its values alone, the key's fields being known: `("EU", MinKey)`, or `42` for a key of one field.
    public static func boundValues(_ bound: BSON.Document) -> String {
        let values = bound.keys.map { field in
            bound[field].map { value -> String in
                switch value {
                case .minKey: "MinKey"
                case .maxKey: "MaxKey"
                default: value.shell(width: 10_000)
                }
            } ?? "?"
        }
        return values.count == 1 ? values[0] : "(" + values.joined(separator: ", ") + ")"
    }

    /// The bound below or above every value of the key: each field MinKey or MaxKey.
    public static func extremeBound(_ key: BSON.Document, max: Bool) -> BSON.Document {
        BSON.Document(key.keys.map { ($0, max ? BSON.maxKey : BSON.minKey) })
    }

    /// The collection's chunks in key order, at most `limit`.
    public func chunks(of collection: ShardedCollection, limit: Int = 500) async throws -> [Chunk] {
        guard let uuid = collection.uuid else { return [] }
        let client = try connected()
        let reply = try await client.run(["find": .string("chunks"), "filter": .document(["uuid": .binary(subtype: 4, data: uuid)]),
                                          "sort": .document(["min": .int32(1)]), "limit": .int32(Int32(limit)),
                                          "projection": .document(["min": .int32(1), "max": .int32(1), "shard": .int32(1), "jumbo": .int32(1)])], database: "config")
        return try await client.documents(reply, database: "config", limit: limit).compactMap { chunk in
            guard let min = chunk["min"]?.document, let max = chunk["max"]?.document, let shard = chunk["shard"]?.stringValue else { return nil }
            return Chunk(min: min, max: max, shard: shard, jumbo: chunk["jumbo"]?.boolValue == true)
        }
    }

    /// Moves the chunk starting at `min` to the shard; moveChunk where moveRange (MongoDB 6) isn't known.
    public func moveRange(_ namespace: String, min: BSON.Document, to shard: String) async throws {
        do {
            _ = try await connected().run(["moveRange": .string(namespace), "min": .document(min), "toShard": .string(shard)], database: "admin")
        } catch let error as MongoError where error.codeName == "CommandNotFound" || error.code == 59 {
            _ = try await connected().run(["moveChunk": .string(namespace), "find": .document(min), "to": .string(shard)], database: "admin")
        }
    }

    /// Splits the chunk holding `middle` into two there.
    public func split(_ namespace: String, at middle: BSON.Document) async throws {
        _ = try await connected().run(["split": .string(namespace), "middle": .document(middle)], database: "admin")
    }
}
