import Foundation
@testable import Databases
import Testing

/// The MongoDB page's validation, export, pipeline builder and completion, without a server.
struct MongoToolsTests {
    @Test func connectionsShowWhoAndWhereWithoutThePassword() throws {
        #expect(try MongoURI("mongodb://ann:secret@db1:27018,db2/shop?authSource=admin").place == "ann@db1:27018 +1/shop")
        #expect(try MongoURI("mongodb+srv://cluster0.example.net").place == "cluster0.example.net")
        #expect(try MongoURI("mongodb://ann:secret@[::1]:27018,db2/shop").place == "ann@[::1]:27018 +1/shop")
        #expect(try MongoURI("mongodb://[::1]/shop").place == "::1/shop")
        #expect(SQLConnection(engine: .postgres, host: "db", port: 5432, database: "app", user: "me", password: "secret").place == "me@db:5432/app")
        #expect(SQLConnection(engine: .redis, host: "cache").place == "cache")
    }

    let fields = [
        MongoCompletion.Field(path: "_id", types: ["ObjectId"]),
        MongoCompletion.Field(path: "address.city", types: ["String"]),
        MongoCompletion.Field(path: "age", types: ["Int32"]),
        MongoCompletion.Field(path: "created", types: ["Date"]),
        MongoCompletion.Field(path: "name", types: ["String"]),
        MongoCompletion.Field(path: "tags", types: ["Array"], elementTypes: ["String"]),
    ]

    /// The labels offered with the caret at `|` in `text`.
    func labels(_ text: String, _ kind: MongoCompletion.Kind = .filter) -> [String] {
        let caret = text.utf16.distance(from: text.utf16.startIndex, to: text.range(of: "|")!.lowerBound.samePosition(in: text.utf16)!)
        return MongoCompletion.suggestions(kind, text: text.replacingOccurrences(of: "|", with: ""), caret: caret, fields: fields).map(\.label)
    }

    /// `text` with the first suggestion named `label` put in at `|`; the caret shown as `|` again.
    func apply(_ label: String, in text: String, _ kind: MongoCompletion.Kind = .filter, multiline: Bool = false) -> String {
        let caret = text.utf16.distance(from: text.utf16.startIndex, to: text.range(of: "|")!.lowerBound.samePosition(in: text.utf16)!)
        let plain = text.replacingOccurrences(of: "|", with: "")
        guard let suggestion = MongoCompletion.suggestions(kind, text: plain, caret: caret, fields: fields, limit: 200).first(where: { $0.label == label }) else {
            return "no \(label) in " + MongoCompletion.suggestions(kind, text: plain, caret: caret, fields: fields, limit: 200).map(\.label).joined(separator: ",")
        }
        let (result, at, _) = MongoCompletion.apply(suggestion, kind: kind, to: plain, caret: caret, multiline: multiline)
        var units = Array(result.utf16)
        units.insert(124, at: at)
        return String(decoding: units, as: UTF16.self)
    }

    @Test func completionKnowsWhereTheCaretIs() {
        // A key at the top: fields, then the root operators; the typed word narrows them.
        #expect(labels("{ |").prefix(6) == ["_id", "address.city", "age", "created", "name", "tags"])
        #expect(labels("{ |").contains("$or"))
        #expect(labels("{ na|") == ["name"])
        // A dotted path's last part finds it.
        #expect(labels("{ cit|") == ["address.city"])
        // Inside a field's object: its operators; in $text: the text ones.
        // The operator typed whole isn't offered again; fields are found by a part of their name too.
        #expect(labels("{ age: { $gt|") == ["$gte"])
        #expect(labels("{ $text: { $|").first == "$search")
        // A value by the field's type: numbers get comparisons, dates ISODate first, arrays their element type.
        #expect(labels("{ age: |").prefix(3) == ["$gt", "$gte", "$lt"])
        #expect(labels("{ created: |").first == "ISODate")
        #expect(labels("{ tags: |").first == "\"…\"")
        #expect(labels("{ name: { $exists: |") == ["true", "false"])
        #expect(labels("{ name: { $type: |").first == "\"double\"")
        // After $or's bracket: fields again; the caret in the middle of the text counts, not its end.
        #expect(labels("{ $or: [{ na| }] }") == ["name"])
        #expect(labels("{ ag|, name: 1 }") == ["age", "tags"])
        // Inside a string: nothing.
        #expect(labels(#"{ name: "Ann|"#).isEmpty)
        // Projection and sort.
        #expect(labels("{ name: |", .project).prefix(2) == ["1", "0"])
        #expect(labels("{ age: |", .sort).prefix(2) == ["1", "-1"])
        #expect(labels("{ |", .sort).last == "$natural")
    }

    @Test func completionPutsTheCaretInTheHole() {
        #expect(apply("name", in: "na|") == "{ name: | }")
        #expect(apply("name", in: "{ na|") == "{ name: |")
        #expect(apply("address.city", in: "{ cit|") == #"{ "address.city": |"#)
        #expect(apply("$in", in: "{ age: { $i|") == "{ age: { $in: [|]")
        #expect(apply("ISODate", in: "{ created: |") == #"{ created: ISODate("|")"#)
        #expect(apply("$regex", in: "{ name: |") == #"{ name: { $regex: /|/, $options: "i" }"#)
        // Changing a key that is there keeps its value.
        #expect(apply("tags", in: "{ ag|e: 30 }") == "{ tags|: 30 }")
    }

    @Test func completionKnowsPipelines() {
        #expect(labels("[|", .pipeline).first == "$match")
        #expect(apply("$match", in: "[|", .pipeline, multiline: true) == "[{\n  $match: {\n    |\n  }\n}")
        #expect(labels("[{ $match: { na|", .pipeline) == ["name"])
        #expect(labels("[{ $group: { _id: null, total: { $s|", .pipeline).contains("$sum"))
        #expect(labels(#"[{ $group: { _id: "$a|"#, .pipeline) == ["$address.city", "$age"])
        #expect(labels("[{ $lookup: { |", .pipeline).first == "from")
        #expect(labels(#"[{ $lookup: { localField: "n|"#, .pipeline) == ["name"])
        // A second key in a stage starts the next stage instead.
        #expect(apply("$limit", in: "[{ $match: {} }, {\n  $match: {}, $li|", .pipeline, multiline: true).contains("}, {\n  $limit: |"))
    }

    @Test func pipelineStagesRoundTrip() throws {
        let stages = try MongoStage.parse(#"[{ $match: { age: { $gt: 30 } } }, { $group: { _id: "$city", n: { $sum: 1 } } }, { $limit: 5 }]"#)
        #expect(stages.map(\.name) == ["$match", "$group", "$limit"])
        #expect(stages[0].body == "{ age: { $gt: 30 } }")
        var edited = stages
        edited[1].isEnabled = false
        let text = MongoStage.pipeline(edited)
        #expect(text == "[\n  { $match: { age: { $gt: 30 } } },\n  { $limit: 5 }\n]")
        #expect(try MongoShell.pipeline(text).count == 2)
        #expect(throws: MongoShell.ParseError.self) { try MongoStage.parse("[{ $match: {}, $limit: 1 }]") }
        #expect(MongoStage.catalog.contains { $0.name == "$lookup" })
    }

    @Test func validatorFromASampledSchema() throws {
        let documents: [BSON.Document] = [
            ["_id": .int32(1), "name": .string("a"), "address": .document(["city": .string("x")]), "tags": .array([.document(["k": .string("t")])])],
            ["_id": .int32(2), "name": .string("b"), "age": .int64(4), "address": .document(["city": .string("y"), "zip": .null]),
             "tags": .array([.document(["k": .string("u")])])],
        ]
        let analysis = MongoSchema.analyze(documents, indexedPaths: [])
        let schema = MongoSession.Schema(sampledDocuments: 2, totalDocuments: 2, fields: analysis.fields, suggestions: [], elapsedMS: 0)
        let validator = try MongoShell.document(MongoSession.validator(from: schema))
        let json = try #require(validator.document?["$jsonSchema"]?.document)
        #expect(json["required"] == .array(["_id", "address", "name", "tags"].map { .string($0) }))
        let properties = try #require(json["properties"]?.document)
        #expect(properties["age"] == .document(["bsonType": .string("long")]))
        #expect(properties["address"]?.document?["bsonType"] == .string("object"))
        #expect(properties["address"]?.document?["required"] == .array([.string("city")]))
        #expect(properties["address"]?.document?["properties"]?.document?["zip"] == .document(["bsonType": .string("null")]))
        #expect(properties["tags"]?.document?["bsonType"] == .string("array"))
        #expect(properties["tags"]?.document?["items"]?.document?["required"] == .array([.string("k")]))
    }

    @Test func exportWritesRelaxedJSONAndFlatCSV() {
        let document: BSON = .document(["_id": .objectId(Data(repeating: 0xAB, count: 12)), "n": .int64(5), "x": .double(2),
                                        "at": .date(1000), "sub": .document(["a": .string("q\"r")]), "list": .array([.int32(1)])])
        #expect(document.relaxedEJSON() == #"{"_id":{"$oid":"abababababababababababab"},"n":5,"x":2.0,"at":{"$date":"1970-01-01T00:00:01.000Z"},"sub":{"a":"q\"r"},"list":[1]}"#)
        #expect(BSON.document(["a": .int32(1)]).relaxedEJSON(indent: "  ") == "{\n  \"a\": 1\n}")
        let row = MongoExport.flatten(document.document!)
        #expect(row.map(\.0) == ["_id", "n", "x", "at", "sub.a", "list"])
        #expect(row.map { MongoExport.csvEscape(MongoExport.csvValue($0.1)) } == ["abababababababababababab", "5", "2", "1970-01-01T00:00:01.000Z", #""q""r""#, "[1]"])
    }
}

/// Against a real MongoDB: `STUDIO_MONGO_LIVE=mongodb://user:password@127.0.0.1:27017`. Works in its own database,
/// dropped at the end.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoValidationExportAndStagesOnALiveServer() async throws {
    let session = MongoSession()
    _ = try await session.connect(ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!)
    let database = "ais_tools_\(UInt32.random(in: 0...UInt32.max))"
    defer { Task { try? await session.dropDatabase(database); await session.close() } }
    let inserted = try await session.insert(database, "people", documents: """
    [{ name: "Ann", age: 31, address: { city: "Riga" }, at: ISODate("2026-01-02T03:04:05Z") },
     { name: "Bob", age: 25, address: { city: "Oslo, \\"N\\"" } },
     { name: "Eve", address: { city: "Rome" } }]
    """)
    #expect(inserted == 3)

    // Validation: none at first; one generated from the schema, set, read back, and what fails it counted.
    #expect(try await session.validation(database, "people") == MongoSession.Validation())
    let schema = try await session.schema(database, "people", filter: "", sampleSize: 100)
    let generated = MongoSession.validator(from: schema)
    #expect(generated.contains("$jsonSchema") && generated.contains("required"))
    let strict = #"{ $jsonSchema: { bsonType: "object", required: ["age"] } }"#
    #expect(try await session.failingValidation(database, "people", validator: strict) == 1)
    try await session.setValidation(database, "people", .init(validator: strict, level: "moderate", action: "warn"))
    let read = try await session.validation(database, "people")
    #expect(read.level == "moderate" && read.action == "warn")
    #expect(try MongoShell.document(read.validator) == MongoShell.document(strict))
    try await session.setValidation(database, "people", .init(validator: ""))
    #expect(try await session.validation(database, "people").validator.isEmpty)

    // Export: a filter in each format, and a pipeline.
    let folder = FileManager.default.temporaryDirectory.appending(path: "ais-export-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var query = MongoSession.Query()
    query.filter = "{ age: { $exists: true } }"
    query.project = "{ _id: 0, name: 1, age: 1, address: 1, at: 1 }"
    query.sort = "name"
    let json = folder.appending(path: "p.json"), lines = folder.appending(path: "p.jsonl"), csv = folder.appending(path: "p.csv")
    #expect(try await session.export(database, "people", query: query, pipeline: nil, format: .json, to: json) == 2)
    #expect(try await session.export(database, "people", query: query, pipeline: nil, format: .jsonLines, to: lines) == 2)
    #expect(try await session.export(database, "people", query: query, pipeline: nil, format: .csv, to: csv) == 2)
    let array = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [[String: Any]]
    #expect(array?.map { $0["name"] as? String } == ["Ann", "Bob"])
    #expect((array?.first?["at"] as? [String: Any])?["$date"] as? String == "2026-01-02T03:04:05.000Z")
    #expect(try String(contentsOf: lines, encoding: .utf8).split(separator: "\n").first == #"{"name":"Ann","age":31,"address":{"city":"Riga"},"at":{"$date":"2026-01-02T03:04:05.000Z"}}"#)
    #expect(try String(contentsOf: csv, encoding: .utf8) == "name,age,address.city,at\nAnn,31,Riga,2026-01-02T03:04:05.000Z\nBob,25,\"Oslo, \"\"N\"\"\",\n")
    let piped = folder.appending(path: "g.jsonl")
    #expect(try await session.export(database, "people", query: nil, pipeline: #"[{ $group: { _id: null, n: { $sum: 1 } } }, { $project: { _id: 0 } }]"#,
                                     format: .jsonLines, to: piped) == 1)
    #expect(try String(contentsOf: piped, encoding: .utf8) == "{\"n\":3}\n")

    // A stage's preview: the output of the stages up to it.
    let preview = try await session.preview(database, "people", stages: [#"{ $match: { age: { $gt: 26 } } }"#, #"{ $project: { _id: 0, name: 1 } }"#])
    #expect(preview.documents.map(\.shell) == [#"{ name: "Ann" }"#])

    // Completion's fields come from a sample.
    let paths = try await session.fieldPaths(database, "people").map(\.path)
    #expect(paths == ["_id", "address", "address.city", "age", "at", "name"])
}

struct MongoCollectionsTests {
    @Test func namesAreChecked() {
        #expect(MongoSession.problem(withCollectionName: "orders") == nil)
        #expect(MongoSession.problem(withCollectionName: "") != nil)
        #expect(MongoSession.problem(withCollectionName: "a$b") != nil)
        #expect(MongoSession.problem(withCollectionName: "system.views") != nil)
        #expect(MongoSession.problem(withDatabaseName: "shop_2") == nil)
        #expect(MongoSession.problem(withDatabaseName: "my shop") != nil)
        #expect(MongoSession.problem(withDatabaseName: "a.b") != nil)
        #expect(MongoSession.problem(withDatabaseName: String(repeating: "a", count: 64)) != nil)
    }

    @Test func optionsBecomeTheCreateCommand() {
        var options = MongoSession.CollectionOptions()
        #expect(options.fields.isEmpty)
        options.kind = .capped
        options.cappedSize = 100
        options.cappedMax = 50
        #expect(options.fields.shell(width: 200) == "{ capped: true, size: NumberLong(4096), max: NumberLong(50) }")
        options.kind = .timeSeries
        options.metaField = " sensor "
        options.expireAfterSeconds = 3600
        #expect(options.fields.shell(width: 200) == #"{ timeseries: { timeField: "timestamp", metaField: "sensor", granularity: "seconds" }, expireAfterSeconds: NumberLong(3600) }"#)
        options.kind = .clustered
        options.expireAfterSeconds = 0
        #expect(options.fields.shell(width: 200) == "{ clusteredIndex: { key: { _id: 1 }, unique: true } }")
    }

    @Test func statsAreRead() {
        let db = MongoSession.databaseStats(["collections": .int32(3), "views": .int32(1), "objects": .int64(10), "dataSize": .double(1000),
                                             "storageSize": .double(4096), "indexes": .int32(4), "indexSize": .double(8192), "fsUsedSize": .double(5), "fsTotalSize": .double(10)])
        #expect(db.collections == 3 && db.views == 1 && db.documents == 10 && db.averageDocument == 100 && db.diskTotal == 10)

        let listed: BSON.Document = ["name": .string("m"), "type": .string("timeseries"),
                                     "options": .document(["timeseries": .document(["timeField": .string("at"), "metaField": .string("sensor"), "granularity": .string("minutes")]),
                                                           "expireAfterSeconds": .int64(60), "validator": .document(["a": .int32(1)])])]
        var stats = MongoSession.collectionStats(options: listed)
        #expect(stats.type == "timeseries" && stats.timeField == "at" && stats.metaField == "sensor" && stats.granularity == "minutes")
        #expect(stats.expireAfterSeconds == 60 && stats.validated)
        MongoSession.add([
            ["storageStats": .document(["count": .int32(2), "size": .double(200), "storageSize": .double(4096), "freeStorageSize": .double(10),
                                        "indexSizes": .document(["_id_": .double(100), "at_1": .double(50)])])],
            ["storageStats": .document(["count": .int32(3), "size": .double(300), "storageSize": .double(4096),
                                        "indexSizes": .document(["_id_": .double(20), "at_1": .double(5)])])],
        ], to: &stats)
        #expect(stats.shards == 2 && stats.documents == 5 && stats.dataSize == 500 && stats.freeStorage == 10)
        #expect(stats.indexes.map(\.name) == ["_id_", "at_1"] && stats.indexes.map(\.size) == [120, 55] && stats.indexSize == 175)

        let view = MongoSession.collectionStats(options: ["type": .string("view"), "options": .document(["viewOn": .string("orders"), "pipeline": .array([.document(["$match": .document([:])])])])])
        #expect(view.viewOn == "orders" && view.pipeline == "[{ $match: {} }]")
    }
}

/// Collections made, copied, renamed, viewed and dropped on a real MongoDB (`STUDIO_MONGO_LIVE`), in a database of
/// the test's, dropped at the end.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoCollectionsAreManagedOnALiveServer() async throws {
    let session = MongoSession()
    _ = try await session.connect(ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!)
    let database = "ais_collections_\(UInt32.random(in: 0...UInt32.max))"
    defer { Task { try? await session.dropDatabase(database); await session.close() } }

    try await session.createCollection(database, "orders")
    #expect(try await session.databases().contains { $0.name == database })
    _ = try await session.insert(database, "orders", documents: #"[{ n: 1, city: "Riga" }, { n: 2, city: "Oslo" }, { n: 3, city: "Riga" }]"#)
    _ = try await session.createIndex(database, "orders", keys: "{ city: 1 }", options: "{}")

    var capped = MongoSession.CollectionOptions()
    capped.kind = .capped
    capped.cappedMax = 10
    try await session.createCollection(database, "log", options: capped)
    var series = MongoSession.CollectionOptions()
    series.kind = .timeSeries
    series.metaField = "sensor"
    try await session.createCollection(database, "readings", options: series)
    try await session.createView(database, "riga", source: "orders", pipeline: #"[{ $match: { city: "Riga" } }]"#)

    let names = try await session.collections(in: database)
    #expect(Set(names.map(\.name)).isSuperset(of: ["orders", "log", "readings", "riga"]))
    #expect(names.first { $0.name == "riga" }?.type == "view")
    #expect(try await session.count(database, "riga", filter: "") == 2)

    #expect(try await session.duplicateCollection(database, from: "orders", to: "orders_copy") == 3)
    #expect(try await session.indexes(database, "orders_copy").map(\.name).contains("city_1"))
    try await session.renameCollection(database, from: "orders_copy", to: "archive")
    await #expect(throws: (any Error).self) { try await session.renameCollection(database, from: "archive", to: "orders") }
    try await session.dropCollection(database, "archive")
    #expect(try await !session.collections(in: database).contains { $0.name == "archive" })

    let stats = try await session.collectionStats(database, "orders")
    #expect(stats.documents == 3 && stats.indexes.map(\.name).sorted() == ["_id_", "city_1"] && stats.storageSize > 0)
    #expect(try await session.collectionStats(database, "log").capped)
    let readings = try await session.collectionStats(database, "readings")
    #expect(readings.type == "timeseries" && readings.metaField == "sensor")
    let view = try await session.collectionStats(database, "riga")
    #expect(view.viewOn == "orders" && view.pipeline?.contains("Riga") == true)
    let db = try await session.databaseStats(database)
    #expect(db.views >= 1 && db.collections >= 3 && db.documents >= 3)
}

struct MongoQueryLibraryTests {
    func find(_ filter: String, sort: String = "", in collection: String = "orders") -> MongoQueryRecord {
        var query = MongoSession.Query()
        query.filter = filter
        query.sort = sort
        query.skip = 40
        return MongoQueryRecord(find: query, connection: "mongo", database: "shop", collection: collection)
    }

    @Test func recentQueriesAreKeptOnceAndNewestFirst() {
        var library = MongoQueryLibrary()
        library.remember(find(""))
        #expect(library.recent.isEmpty)
        library.remember(find("{ status: 'new' }"))
        library.remember(find("{ status: 'paid' }", sort: "{ at: -1 }"))
        library.remember(find("  { status:   'new' }  "))
        #expect(library.recent("mongo", "shop", "orders", kind: .find).map(\.filter) == ["{ status:   'new' }", "{ status: 'paid' }"])
        #expect(library.recent("mongo", "shop", "customers", kind: .find).isEmpty)
        #expect(library.recent[1].summary == "{ status: 'paid' } · sort { at: -1 }")

        let restored = library.recent[1].query(keeping: { var q = MongoSession.Query(); q.maxTimeMS = 5; q.skip = 9; return q }())
        #expect(restored.filter == "{ status: 'paid' }" && restored.sort == "{ at: -1 }" && restored.maxTimeMS == 5 && restored.skip == 0)

        for index in 0..<(MongoQueryLibrary.recentLimit + 5) { library.remember(find("{ n: \(index) }")) }
        #expect(library.recent.count == MongoQueryLibrary.recentLimit)
        library.clearRecent("mongo", "shop", "orders", kind: .find)
        #expect(library.recent.isEmpty)
    }

    @Test func savedQueriesHaveNamesAndResults() throws {
        var library = MongoQueryLibrary()
        let open = library.save(find("{ status: 'new' }"), as: " Open orders ")
        #expect(open.name == "Open orders")
        library.save(find("{ status: 'new' }"), as: "New ones")
        #expect(library.saved.count == 1 && library.saved[0].name == "New ones")
        #expect(library.isSaved(find("{ status: 'new' }")))
        var ran = find("{ status: 'new' }")
        ran.count = 12
        ran.elapsedMS = 3
        library.remember(ran)
        #expect(library.saved[0].count == 12 && library.recent[0].name == nil)

        var pipeline = MongoQueryRecord(pipeline: "[{ $group: { _id: '$city' } }]", connection: "mongo", database: "shop", collection: "orders")
        library.save(pipeline, as: "By city")
        pipeline.pipeline = "[{ $group:   { _id: '$city' } }]"
        #expect(library.isSaved(pipeline))
        #expect(library.saved("mongo", "shop", "orders", kind: .aggregate).map(\.name) == ["By city"])
        library.rename(open.id, to: "x")
        library.forget(library.saved[0].id)
        #expect(library.saved.map(\.name) == ["By city"])

        let file = FileManager.default.temporaryDirectory.appending(path: "mq-\(UUID().uuidString)/queries.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try library.write(to: file)
        #expect(MongoQueryLibrary.load(from: file) == library)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(MongoQueryLibrary.load(from: file.appending(path: "missing")) == MongoQueryLibrary())
    }
}

@Suite struct MongoCodeExportTests {
    var query: MongoSession.Query {
        var query = MongoSession.Query()
        query.filter = "{ _id: ObjectId('6b17c7f20d3646e26bed0745'), at: { $gte: ISODate('2026-12-08T09:03:46.384Z') }, n: NumberLong(5), name: /^ab/i }"
        query.project = "{ name: 1 }"
        query.sort = "{ at: -1 }"
        query.collation = "{ locale: 'en', strength: 2 }"
        query.skip = 10
        return query
    }

    func code(_ language: MongoCodeExport.Language, _ source: MongoCodeExport.Source? = nil) throws -> String {
        try MongoCodeExport.code(language, source ?? .find(query), database: "shop", collection: "orders",
                                 uri: "mongodb://studio:secret@127.0.0.1:27018/?authSource=admin")
    }

    @Test func thePasswordIsLeftOut() {
        #expect(MongoCodeExport.withoutPassword("mongodb://studio:secret@a:1,b:2/db?x=1") == "mongodb://studio:<password>@a:1,b:2/db?x=1")
        #expect(MongoCodeExport.withoutPassword("mongodb+srv://studio@cluster.example.net") == "mongodb+srv://studio@cluster.example.net")
        #expect(MongoCodeExport.withoutPassword("mongodb://127.0.0.1:27017") == "mongodb://127.0.0.1:27017")
    }

    @Test func everyLanguageKeepsTheTypes() throws {
        for language in MongoCodeExport.Language.allCases {
            let text = try code(language)
            #expect(!text.contains("secret"), "\(language)")
            #expect(text.contains("6b17c7f20d3646e26bed0745"), "\(language)")
            #expect(text.contains("shop") && text.contains("orders"), "\(language)")
        }
        let python = try code(.python)
        #expect(python.contains("from bson.objectid import ObjectId"))
        #expect(python.contains("datetime(2026, 12, 8, 9, 3, 46, 384000, tzinfo=timezone.utc)"))
        #expect(python.contains("Int64(5)"))
        #expect(python.contains("Regex(\"^ab\", \"i\")"))
        #expect(python.contains("sort = [(\"at\", -1)]"))
        #expect(python.contains("collation={\"locale\": \"en\", \"strength\": 2}"))
        #expect(python.contains("skip=10") && python.contains("limit=20") && !python.contains("max_time_ms"))
        let java = try code(.java)
        #expect(java.contains(".collation(Collation.builder().locale(\"en\").collationStrength(CollationStrength.fromInt(2)).build())"))
        #expect(java.contains("new Date(1796720626384L)") && java.contains("5L"))
        let csharp = try code(.csharp)
        #expect(csharp.contains("new Collation(\"en\", strength: CollationStrength.Secondary)"))
        let go = try code(.go)
        #expect(go.contains("SetCollation(&options.Collation{Locale: \"en\", Strength: 2})"))
        #expect(go.contains("func objectID(hex string) bson.ObjectID"))
        let rust = try code(.rust)
        #expect(rust.contains("use mongodb::{bson::{DateTime, Document, Regex, doc, oid::ObjectId}, Client};"))
        #expect(rust.contains(".strength(CollationStrength::Secondary)"))
        let node = try code(.typescript)
        #expect(node.contains("import { MongoClient, BSONRegExp, Long, ObjectId, type FindOptions } from \"mongodb\";"))
        let shell = try code(.shell)
        #expect(shell.contains(".collation({ locale: \"en\", strength: 2 })"))
    }

    @Test func aPipelineIsWrittenToo() throws {
        let source = MongoCodeExport.Source.pipeline("[{ $match: { status: 'paid' } }, { $group: { _id: '$city', n: { $sum: 1 } } }]")
        #expect(try code(.go, source).contains("pipeline := mongo.Pipeline{"))
        #expect(try code(.php, source).contains("$collection->aggregate($pipeline)"))
        #expect(try code(.ruby, source).contains("'$group' => {"))
        #expect(try code(.rust, source).contains("doc! { \"$match\": { \"status\": \"paid\" } },"))
    }
}

extension MongoCodeExportTests {
    /// `STUDIO_EXPORT_DIR=…` writes every language's find and pipeline there, to be compiled by hand.
    @Test func writesTheProgramsWhenAsked() throws {
        guard let folder = ProcessInfo.processInfo.environment["STUDIO_EXPORT_DIR"] else { return }
        let pipeline = MongoCodeExport.Source.pipeline("[{ $match: { status: 'paid', d: NumberDecimal('1.50'), u: UUID('0e0a3a59-34b5-4b6a-9b9a-1f6c0d1e2f30'), t: Timestamp(5, 1), x: 1.5, y: Double(2), z: null, k: MinKey() } }, { $group: { _id: '$city', n: { $sum: 1 } } }, { $sort: { n: -1 } }]")
        for language in MongoCodeExport.Language.allCases {
            var real = MongoSession.Query()
            (real.filter, real.sort, real.collation, real.limit) = ("{ status: 'shipped' }", "{ customerId: -1 }", "{ locale: 'en', strength: 2 }", 3)
            let grouped = MongoCodeExport.Source.pipeline("[{ $group: { _id: '$status', n: { $sum: 1 } } }, { $sort: { _id: 1 } }]")
            for (name, source) in [("find", MongoCodeExport.Source.find(query)), ("pipeline", pipeline), ("real", .find(real)), ("grouped", grouped)] {
                let url = URL(fileURLWithPath: folder).appending(path: "\(name)-\(language.rawValue)").appending(path: language.fileName)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try code(language, source).write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}

@Suite struct MongoUsersTests {
    @Test func rolesAreReadAsTyped() {
        #expect(MongoSession.RoleRef.parse("readWrite, read@analytics , ", database: "shop")
                == [.init(role: "readWrite", db: "shop"), .init(role: "read", db: "analytics")])
    }

    @Test func usersAndRolesAreReadFromTheirReplies() {
        let users = MongoSession.users(["users": .array([
            .document(["user": .string("app"), "db": .string("shop"), "roles": .array([.document(["role": .string("readWrite"), "db": .string("shop")])]),
                       "mechanisms": .array([.string("SCRAM-SHA-256")]), "customData": .document(["team": .string("web")])]),
            .document(["user": .string("root"), "db": .string("admin"), "roles": .array([]), "customData": .document([:])]),
        ])])
        #expect(users.map(\.id) == ["root@admin", "app@shop"])
        #expect(users[1].roles == [.init(role: "readWrite", db: "shop")])
        #expect(users[1].customData == "{ team: \"web\" }" && users[0].customData == nil)

        let roles = MongoSession.roles(["roles": .array([.document([
            "role": .string("reporter"), "db": .string("shop"), "isBuiltin": .bool(false),
            "roles": .array([.document(["role": .string("read"), "db": .string("analytics")])]),
            "privileges": .array([
                .document(["resource": .document(["db": .string("shop"), "collection": .string("")]), "actions": .array([.string("find"), .string("collStats")])]),
                .document(["resource": .document(["cluster": .bool(true)]), "actions": .array([.string("serverStatus")])]),
                .document(["resource": .document(["db": .string(""), "collection": .string("orders")]), "actions": .array([.string("find")])]),
            ]),
        ])])])
        #expect(roles.first?.privileges.map(\.resource) == ["shop.*", "cluster", "*.orders"])
        #expect(roles.first?.privileges.first?.actions == ["collStats", "find"])
        #expect(roles.first?.roles == [.init(role: "read", db: "analytics")])
    }

    @Test func namesAndPasswords() {
        #expect(MongoSession.problem(withUserName: "") != nil)
        #expect(MongoSession.problem(withUserName: " app") != nil)
        #expect(MongoSession.problem(withUserName: "app") == nil)
        #expect(MongoSession.problem(withRoleName: "a@b") != nil)
        let password = MongoSession.generatedPassword()
        #expect(password.count == 24 && password != MongoSession.generatedPassword())
    }
}

/// Users and roles made, changed and dropped on a real MongoDB (see `STUDIO_MONGO_LIVE`); the user signs in with its password.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoUsersAreManagedOnALiveServer() async throws {
    let live = ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!
    let session = MongoSession()
    _ = try await session.connect(live)
    let suffix = UInt32.random(in: 0...UInt32.max)
    let (user, role, database) = ("ais_user_\(suffix)", "ais_role_\(suffix)", "ais_users_\(suffix)")
    defer { Task { try? await session.dropUser(user, in: database); try? await session.dropRole(role, in: database); await session.close() } }

    let signedIn = try await session.signedIn()
    #expect(!signedIn.users.isEmpty)

    try await session.createRole(role, in: database, privileges: "[{ resource: { db: '\(database)', collection: '' }, actions: ['find', 'listCollections'] }]",
                                 inherits: [.init(role: "read", db: database)])
    let password = MongoSession.generatedPassword()
    try await session.createUser(user, in: database, password: password, roles: [.init(role: "readWrite", db: database)])
    try await session.grant([.init(role: role, db: database)], to: user, in: database)
    var found = try await session.users().first { $0.user == user }
    #expect(found?.roles == [.init(role: role, db: database), .init(role: "readWrite", db: database)].sorted())
    try await session.revoke([.init(role: "readWrite", db: database)], from: user, in: database)
    found = try await session.users().first { $0.user == user }
    #expect(found?.roles == [.init(role: role, db: database)])

    let roles = try await session.roles(in: [database])
    let made = roles.first { $0.role == role }
    #expect(made?.isBuiltin == false && made?.privileges.first?.resource == "\(database).*" && made?.roles == [.init(role: "read", db: database)])
    #expect(roles.contains { $0.role == "root" && $0.isBuiltin })

    // The new user signs in with the password, then with a changed one.
    let host = live.components(separatedBy: "@").last!.components(separatedBy: "/").first!
    let other = MongoSession()
    _ = try await other.connect("mongodb://\(user):\(password)@\(host)/?authSource=\(database)")
    await other.close()
    let changed = MongoSession.generatedPassword()
    try await session.changePassword(of: user, in: database, to: changed)
    _ = try await other.connect("mongodb://\(user):\(changed)@\(host)/?authSource=\(database)")
    await other.close()

    try await session.dropUser(user, in: database)
    try await session.dropRole(role, in: database)
    #expect(try await session.users().contains { $0.user == user } == false)
}

@Suite struct MongoOplogTests {
    @Test func entriesAreReadAndSummed() throws {
        let update = try #require(MongoSession.oplogEntry([
            "ts": .timestamp(t: 1_800_000_000, i: 3), "op": .string("u"), "ns": .string("shop.orders"),
            "o": .document(["$v": .int32(2), "diff": .document(["u": .document(["status": .string("paid")])])]),
            "o2": .document(["_id": .int32(7)]), "wall": .date(1_800_000_000_123),
        ]))
        #expect(update.kind == .update && update.id == "1800000000.3")
        #expect(update.summary == "_id: 7 · { $v: 2, diff: { u: { status: \"paid\" } } }")
        #expect(update.time == Date(timeIntervalSince1970: 1_800_000_000.123))
        let transaction = try #require(MongoSession.oplogEntry([
            "ts": .timestamp(t: 1, i: 1), "op": .string("c"), "ns": .string("admin.$cmd"),
            "o": .document(["applyOps": .array([.document([:]), .document([:])])]),
        ]))
        #expect(transaction.summary == "Transaction of 2 operations")
        #expect(MongoSession.oplogEntry(["op": .string("i")]) == nil)
    }

    @Test func theFilterNarrowsByNamespaceAndKind() {
        var filter = MongoSession.OplogFilter()
        #expect(filter.bson["$or"]?.array?.count == 2)
        filter.namespace = "shop"
        #expect(filter.bson["$and"]?.array?.count == 2)
        filter.namespace = "shop.orders"
        filter.kinds = Set(MongoSession.OplogEntry.Kind.allCases)
        #expect(filter.bson == ["$or": .array([.document(["ns": .string("shop.orders")]), .document(["o.applyOps.ns": .string("shop.orders")])])])
        filter.namespace = "shop"
        let entry = MongoSession.OplogEntry(t: 1, i: 1, time: .now, kind: .insert, op: "i", namespace: "shopping.orders", object: [:], raw: [:])
        #expect(!filter.matches(entry))
    }

    @Test func aBatchIsUnfolded() {
        let parts = MongoSession.oplogEntries([
            "ts": .timestamp(t: 5, i: 1), "op": .string("c"), "ns": .string("admin.$cmd"),
            "o": .document(["applyOps": .array([
                .document(["op": .string("i"), "ns": .string("shop.orders"), "o": .document(["_id": .int32(1)])]),
                .document(["op": .string("i"), "ns": .string("shop.orders"), "o": .document(["_id": .int32(2)])]),
            ])]),
        ], newestFirst: true)
        #expect(parts.map(\.id) == ["5.1.1", "5.1.0"])
        #expect(parts.allSatisfy { $0.kind == .insert && $0.batchSize == 2 && !$0.inTransaction })
    }

    @Test func profiledOperationsAreRead() {
        let operation = MongoSession.profiledOperation([
            "op": .string("query"), "ns": .string("shop.orders"), "millis": .int32(120), "docsExamined": .int32(5000), "nreturned": .int32(2),
            "keysExamined": .int32(0), "planSummary": .string("COLLSCAN"), "ts": .date(1_800_000_000_000),
            "command": .document(["find": .string("orders"), "filter": .document(["city": .string("Riga")]), "lsid": .document([:]), "$db": .string("shop")]),
        ], index: 0)
        #expect(operation.command == "{ find: \"orders\", filter: { city: \"Riga\" } }")
        #expect(operation.examinedPerReturned == 2500 && operation.planSummary == "COLLSCAN")
    }
}

/// The oplog and the profiler on a replica set: `STUDIO_MONGO_RS_LIVE=mongodb://127.0.0.1:27019/?directConnection=true`
/// (scripts/test-databases' mongo-rs). Works in a database of its own and drops it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_RS_LIVE"] != nil))
func mongoOplogAndProfilerOnALiveReplicaSet() async throws {
    let session = MongoSession()
    _ = try await session.connect(ProcessInfo.processInfo.environment["STUDIO_MONGO_RS_LIVE"]!)
    let database = "ais_oplog_\(UInt32.random(in: 0...UInt32.max))"
    defer { Task { try? await session.dropDatabase(database); await session.close() } }

    let window = try await session.oplogWindow()
    #expect(window.maxBytes > 0 && window.first != nil)

    _ = try await session.insert(database, "orders", documents: "[{ _id: 1, city: 'Riga' }, { _id: 2, city: 'Oslo' }]")
    _ = try await session.update(database, "orders", filter: "{ _id: 1 }", update: "{ $set: { city: 'Tallinn' } }", many: false)
    _ = try await session.delete(database, "orders", filter: "{ _id: 2 }", many: false)
    var filter = MongoSession.OplogFilter()
    filter.namespace = database
    let entries = try await session.oplog(filter, limit: 50)
    #expect(entries.filter { $0.namespace == "\(database).orders" }.map(\.kind) == [.delete, .update, .insert, .insert])
    filter.namespace = "\(database).orders"
    filter.kinds = [.update]
    #expect(try await session.oplog(filter, limit: 50).first?.target?["_id"] == .int32(1))

    // Following: only what came after the newest seen.
    let newest = try #require(entries.first)
    _ = try await session.insert(database, "orders", documents: "[{ _id: 3 }, { _id: 4 }]")
    filter.kinds = [.insert]
    let after = try await session.oplog(filter, limit: 50, after: (newest.t, newest.i))
    #expect(after.map { $0.object["_id"] } == [.int32(3), .int32(4)])

    // The profiler records every operation at level 2, then is cleared and turned off.
    try await session.setProfiler(database, .init(level: 2, slowMS: 50))
    #expect(try await session.profiler(database) == .init(level: 2, slowMS: 50))
    _ = try await session.find(database, "orders", MongoSession.Query())
    let profiled = try await session.profiled(database, collection: "orders", limit: 20)
    #expect(profiled.contains { $0.op == "query" && $0.command.contains("find") })
    try await session.clearProfile(database)
    #expect(try await session.profiled(database, limit: 20).allSatisfy { !$0.namespace.hasSuffix(".orders") })
    #expect(try await session.profiler(database).level == 2)
    try await session.setProfiler(database, .init())
}

@Suite struct MongoShardingTests {
    @Test func boundsFollowTheKey() throws {
        let key: BSON.Document = ["region": .int32(1), "_id": .int32(1)]
        let bound = try MongoSession.keyBound("{ _id: MinKey, region: 'EU' }", key: key)
        #expect(bound.keys == ["region", "_id"] && bound["_id"] == .minKey)
        #expect(MongoSession.boundValues(bound) == "(\"EU\", MinKey)")
        #expect(MongoSession.boundValues(["n": .int32(42)]) == "42")
        #expect(throws: MongoError.self) { try MongoSession.keyBound("{ region: 'EU' }", key: key) }
        #expect(throws: MongoError.self) { try MongoSession.keyBound("{ region: 'EU', _id: 1, x: 2 }", key: key) }
        #expect(MongoSession.extremeBound(key, max: true) == ["region": .maxKey, "_id": .maxKey])
    }

    @Test func keysAndWindows() throws {
        #expect(try MongoSession.shardKey("city") == .document(["city": .int32(1)]))
        #expect(try MongoSession.shardKey("{ _id: 'hashed' }") == .document(["_id": .string("hashed")]))
        #expect(throws: (any Error).self) { try MongoSession.shardKey("") }
        #expect(MongoSession.isWindowTime("02:30") && MongoSession.isWindowTime("23:59"))
        #expect(!MongoSession.isWindowTime("24:00") && !MongoSession.isWindowTime("2:30"))
    }

    @Test func repliesAreRead() {
        let removal = MongoSession.shardRemoval(["state": .string("ongoing"), "remaining": .document(["chunks": .int64(12)]),
                                                 "dbsToMove": .array([.string("shop")])])
        #expect(removal == .init(state: "ongoing", remainingChunks: 12, databasesToMove: ["shop"]))
        let analysis = MongoSession.shardKeyAnalysis(["keyCharacteristics": .document([
            "numDocsTotal": .int64(2000), "numDistinctValues": .int64(4), "isUnique": .bool(false),
            "monotonicity": .document(["type": .string("not monotonic")]), "avgDocSizeBytes": .int32(60),
            "mostCommonValues": .array([.document(["value": .document(["city": .string("Riga")]), "frequency": .int64(500)])]),
        ])])
        #expect(analysis.distinctValues == 4 && analysis.monotonicity == "not monotonic")
        #expect(analysis.mostCommon.first?.value == "{ city: \"Riga\" }" && analysis.mostCommon.first?.count == 500)
    }
}

/// Sharding on a real cluster: `STUDIO_MONGO_SHARDED_LIVE=mongodb://127.0.0.1:27020` (scripts/test-databases' mongos,
/// shards shard1 and shard2). Works in a database of its own, puts back what it changed and drops it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_SHARDED_LIVE"] != nil))
func mongoShardingOnALiveCluster() async throws {
    let session = MongoSession()
    _ = try await session.connect(ProcessInfo.processInfo.environment["STUDIO_MONGO_SHARDED_LIVE"]!)
    let database = "ais_shard_\(UInt32.random(in: 0...UInt32.max))"
    // Awaited at the end rather than in a defer, whose Task the test process may outlive.
    func cleanUp() async {
        try? await session.setBalancerWindow(nil)
        try? await session.dropDatabase(database)
        await session.close()
    }

    var sharding = try await session.sharding()
    #expect(sharding.shards.map(\.name) == ["shard1", "shard2"])

    _ = try await session.insert(database, "orders", documents: "[" + (0..<2000).map { "{ _id: \($0), city: '\(["Riga", "Oslo", "Tallinn", "Vilnius"][$0 % 4])' }" }.joined(separator: ",") + "]")
    _ = try await session.createIndex(database, "orders", keys: "{ city: 1 }", options: "{}")
    let analysis = try await session.analyzeShardKey("\(database).orders", key: "city")
    #expect(analysis.distinctValues == 4 && analysis.documents == 2000)

    // An empty collection sharded on a hashed key starts with chunks on both shards.
    try await session.shardCollection("\(database).events", key: "{ _id: 'hashed' }", unique: false)
    try await session.shardCollection("\(database).orders", key: "{ city: 1 }", unique: false)
    sharding = try await session.sharding()
    let events = try #require(sharding.collections.first { $0.namespace == "\(database).events" })
    #expect(events.keyText == "{ _id: \"hashed\" }" && Set(events.chunks.keys) == ["shard1", "shard2"] && events.balancing)
    let primary = try #require(sharding.databases.first { $0.name == database }?.primary)
    let other = primary == "shard1" ? "shard2" : "shard1"

    try await session.setBalancing("\(database).events", enabled: false)
    #expect(try await session.sharding().collections.first { $0.namespace == "\(database).events" }?.balancing == false)
    try await session.setBalancing("\(database).events", enabled: true)

    try await session.setBalancerWindow(("01:00", "05:30"))
    #expect(try await session.sharding().balancer.window?.start == "01:00")
    try await session.setBalancerWindow(nil)
    #expect(try await session.sharding().balancer.window == nil)

    try await session.addShard(other, toZone: "ais-zone")
    #expect(try await session.sharding().shards.first { $0.name == other }?.zones == ["ais-zone"])

    // Orders split at Riga, the upper chunk moved; then [Oslo, Riga) kept on the zone, and the range taken back.
    let orders = try #require(sharding.collections.first { $0.namespace == "\(database).orders" })
    try await session.setBalancing(orders.namespace, enabled: false)
    #expect(try await session.chunks(of: orders).count == 1)
    try await session.split(orders.namespace, at: ["city": .string("Riga")])
    var chunks = try await session.chunks(of: orders)
    #expect(chunks.count == 2 && chunks[1].minText == "{ city: \"Riga\" }" && chunks[0].min["city"] == .minKey)
    try await session.moveRange(orders.namespace, min: chunks[1].min, to: chunks[0].shard == "shard1" ? "shard2" : "shard1")
    chunks = try await session.chunks(of: orders)
    #expect(Set(chunks.map(\.shard)).count == 2)
    let low = try MongoSession.keyBound("{ city: 'Oslo' }", key: try #require(orders.key))
    let high = try MongoSession.keyBound("{ city: 'Riga' }", key: try #require(orders.key))
    try await session.updateZoneRange(orders.namespace, min: low, max: high, zone: "ais-zone")
    #expect(try await session.sharding().zoneRanges.contains { $0.namespace == orders.namespace && $0.zone == "ais-zone" && $0.minText == "{ city: \"Oslo\" }" })
    try await session.updateZoneRange(orders.namespace, min: low, max: high, zone: nil)
    #expect(try await session.sharding().zoneRanges.contains { $0.namespace == orders.namespace } == false)
    try await session.removeShard(other, fromZone: "ais-zone")

    // Unsharded again, then moved; the database's primary moved to the other shard.
    try await session.unshardCollection("\(database).events", to: primary)
    try await session.moveCollection("\(database).events", to: other)
    _ = try await session.insert(database, "notes", documents: "[{ n: 1 }]")
    try await session.movePrimary(database, to: other)
    sharding = try await session.sharding()
    #expect(sharding.databases.first { $0.name == database }?.primary == other)
    #expect(sharding.collections.first { $0.namespace == "\(database).events" }?.key == nil)
    await cleanUp()
}

@Suite struct MongoReplicaSetTests {
    private func config(_ members: [BSON.Document]) -> BSON.Document {
        ["_id": .string("rs1"), "version": .int32(3), "members": .array(members.map(BSON.document))]
    }

    private func member(_ id: Int32, _ port: Int, _ extra: BSON.Document = [:]) -> BSON.Document {
        var member: BSON.Document = ["_id": .int32(id), "host": .string("h:\(port)")]
        for (key, value) in extra.fields { member[key] = value }
        return member
    }

    @Test func aMemberIsReachedWithTheSameSignIn() async throws {
        let uri = try await MongoURI.member("mongodb://ann:p%40ss@db1:27017,db2:27017/shop?replicaSet=rs1&authSource=admin&tls=true", host: "db2:27018")
        let parsed = try MongoURI(uri)
        #expect(parsed.hosts.map { "\($0.host):\($0.port)" } == ["db2:27018"])
        #expect(parsed.user == "ann" && parsed.password == "p@ss" && parsed.database == "shop")
        #expect(parsed.options["replicaset"] == nil && parsed.options["directconnection"] == "true")
        #expect(parsed.options["authsource"] == "admin" && parsed.options["tls"] == "true")
    }

    @Test func configurationsAreCheckedAsTheServerChecksThem() {
        let healthy = (0..<3).map { MongoSession.ReplicaMember(id: $0, host: "h:\(27021 + $0)", state: $0 == 0 ? "PRIMARY" : "SECONDARY", healthy: true) }
        let current = config((0..<3).map { member(Int32($0), 27021 + $0) })
        #expect(MongoReplication.check(current: current, next: current, members: healthy).errors.isEmpty)

        var hidden = current
        try? MongoReplication.update("h:27022", .init(hidden: true), in: &hidden)
        #expect(MongoReplication.members(hidden)[1]["priority"] == .int32(0))
        var wrong = current
        wrong["members"] = .array([member(0, 27021, ["hidden": .bool(true)]), member(1, 27022, ["arbiterOnly": .bool(true), "priority": .int32(1)])].map(BSON.document))
        let errors = MongoReplication.validate(wrong).errors
        #expect(errors.contains { $0.contains("hidden member has priority 0") })
        #expect(errors.contains { $0.contains("arbiter has priority 0") })

        // Two voting members at once, and a majority that would be gone.
        var bigger = current
        try? MongoReplication.add(.init(host: "h:27024"), to: &bigger)
        try? MongoReplication.add(.init(host: "h:27025"), to: &bigger)
        let plan = MongoReplication.check(current: current, next: bigger, members: healthy)
        #expect(plan.errors.contains { $0.contains("one voting member at a time") })
        #expect(plan.errors.contains { $0.contains("Only 3 of 5") } == false)
        var down = healthy
        down[1].healthy = false
        down[2].healthy = false
        #expect(MongoReplication.check(current: current, next: current, members: down).errors.contains { $0.contains("Only 1 of 3") })

        var four = current
        try? MongoReplication.add(.init(host: "h:27024"), to: &four)
        #expect(MongoReplication.members(four).last?["_id"] == .int32(3))
        #expect(MongoReplication.validate(four).warnings.contains { $0.contains("4 voting members") })
        #expect(throws: MongoError.self) { try MongoReplication.add(.init(host: "H:27021"), to: &four) }
        try? MongoReplication.remove("h:27024", from: &four)
        #expect(MongoReplication.members(four).count == 3)

        var hiddenMember = MongoReplication.NewMember(host: "h:27026", kind: .hidden)
        hiddenMember.votes = 0
        var withHidden = current
        try? MongoReplication.add(hiddenMember, to: &withHidden)
        #expect(MongoReplication.votingChanges(current, withHidden) == 0)
        #expect(MongoReplication.members(withHidden).last?["hidden"] == .bool(true))
    }

    @Test func statusIsRead() {
        let status: BSON.Document = ["set": .string("rs1"), "term": .int64(4), "members": .array([
            .document(["_id": .int32(0), "name": .string("h:1"), "stateStr": .string("PRIMARY"), "health": .double(1), "self": .bool(true),
                       "optimeDate": .date(10_000), "electionDate": .date(1_000)]),
            .document(["_id": .int32(1), "name": .string("h:2"), "stateStr": .string("SECONDARY"), "health": .double(1),
                       "optimeDate": .date(7_000), "syncSourceHost": .string("h:1"), "pingMs": .int64(2)]),
            .document(["_id": .int32(2), "name": .string("h:3"), "stateStr": .string("(not reachable/healthy)"), "health": .double(0),
                       "lastHeartbeatMessage": .string("Connection refused")]),
        ])]
        let config = config([member(0, 1), member(1, 2, ["priority": .int32(0), "hidden": .bool(true), "secondaryDelaySecs": .int32(3600)]),
                             member(2, 3, ["tags": .document(["dc": .string("east")])])])
        let set = MongoSession.replicaSet(status: status, config: config)
        #expect(set.name == "rs1" && set.term == 4 && set.configVersion == 3 && set.primary == "h:1" && set.healthy == 2)
        #expect(set.members[0].isSelf && set.members[0].lag == nil)
        #expect(set.members[1].lag == 3 && set.members[1].syncSource == "h:1" && set.members[1].hidden && set.members[1].delay == 3600 && !set.members[1].electable)
        #expect(set.members[2].heartbeatMessage == "Connection refused" && set.members[2].tags == ["dc": "east"])
    }

    @Test func logLinesAndVersions() {
        let line = MongoReplication.logLine(#"{"t":{"$date":"2026-12-09T10:00:00.123+00:00"},"s":"I","c":"REPL","id":21358,"ctx":"x","msg":"Replica set state transition","attr":{"newState":"PRIMARY"}}"#, id: 0)
        #expect(line.severity == "I" && line.component == "REPL" && line.message == "Replica set state transition" && line.details == #"{"newState":"PRIMARY"}"#)
        #expect(line.time != nil)
        #expect(MongoReplication.logLine("plain text", id: 1).message == "plain text")
        let storage = MongoReplication.logLine(#"{"t":{"$date":"2026-12-09T10:00:00.000+00:00"},"s":"I","c":"WTCHKPT","msg":"WiredTiger message","attr":{"message":{"ts_sec":1,"msg":"saving checkpoint snapshot min: 4"}}}"#, id: 2)
        #expect(storage.message == "saving checkpoint snapshot min: 4" && storage.details.isEmpty)
        #expect(MongoReplication.featureCompatibilityChoices(serverVersion: "8.0.4") == ["8.0", "7.0"])
        #expect(MongoReplication.featureCompatibilityChoices(serverVersion: "8.2.1") == ["8.2", "8.1"])
    }
}

/// Elections and members on a real set: `STUDIO_MONGO_RS1_LIVE=mongodb://127.0.0.1:27021,127.0.0.1:27022,127.0.0.1:27023/?replicaSet=rs1`
/// (scripts/test-databases' rs1, with a spare mongod on 27024). The primary goes back to 27021 at the end.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_RS1_LIVE"] != nil), .timeLimit(.minutes(10)))
func mongoReplicaSetOnALiveSet() async throws {
    let control = MongoReplication(uri: ProcessInfo.processInfo.environment["STUDIO_MONGO_RS1_LIVE"]!)
    var set = try await control.read()
    #expect(set.name == "rs1" && set.members.count == 3 && set.healthy == 3)
    let start = try #require(set.primary)
    let secondaries = set.members.filter(\.isSecondary).map(\.host)
    #expect(secondaries.count == 2)

    // A member's own: frozen and let go, maintenance on and off, synced from the other secondary.
    try await control.freeze(secondaries[0], seconds: 30)
    try await control.freeze(secondaries[0], seconds: 0)
    try await control.maintenance(secondaries[0], on: true)
    // The primary hears of it with the next heartbeat.
    var recovering = false
    for _ in 0..<20 where !recovering {
        recovering = try await control.read().members.first { $0.host == secondaries[0] }?.state == "RECOVERING"
        if !recovering { try await Task.sleep(for: .milliseconds(500)) }
    }
    #expect(recovering)
    try await control.maintenance(secondaries[0], on: false)
    _ = try await control.syncFrom(secondaries[1], source: secondaries[0])
    #expect(try await !control.status(secondaries[0]).isEmpty)
    #expect(try await control.log(secondaries[0]).contains { $0.component == "REPL" })

    // Made primary, then stepped down.
    let target = secondaries[1]
    _ = try await control.makePrimary(target)
    #expect(try await control.read().primary == target)
    try await control.stepDown(seconds: 10, catchUp: 10)
    let after = try await control.waitForPrimary(nil, seconds: 60)
    #expect(after != target)

    // The spare joins hidden without a vote, gets a tag, and leaves.
    var spare = MongoReplication.NewMember(host: "127.0.0.1:27024", kind: .hidden)
    spare.votes = 0
    var plan = try await control.plan(MongoReplication.adding(spare))
    #expect(plan.errors.isEmpty)
    try await control.apply(plan)
    set = try await control.read()
    #expect(set.members.contains { $0.host == "127.0.0.1:27024" && $0.hidden && $0.votes == 0 })
    plan = try await control.plan(MongoReplication.updating("127.0.0.1:27024", .init(tags: ["use": "reports"])))
    try await control.apply(plan)
    #expect(try await control.read().members.first { $0.host == "127.0.0.1:27024" }?.tags == ["use": "reports"])
    plan = try await control.plan(MongoReplication.removing("127.0.0.1:27024"))
    try await control.apply(plan)
    #expect(try await control.read().members.count == 3)

    // Settings: the default write concern, the feature compatibility version set to what it is.
    try await control.setDefaultWriteConcern(w: "majority", journal: nil, timeoutMS: nil)
    set = try await control.read()
    #expect(set.defaultWriteConcern?["w"] == .string("majority") && set.writeConcernSource == "global")
    let fcv = try #require(set.featureCompatibility)
    try await control.setFeatureCompatibility(fcv, serverVersion: "8.0")

    _ = try await control.makePrimary(start)
    #expect(try await control.read().primary == start)
}
