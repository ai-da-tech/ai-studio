import Foundation
@testable import Databases
import Testing

/// The MongoDB page's validation, export, pipeline builder and completion, without a server.
struct MongoToolsTests {
    @Test func connectionsShowWhoAndWhereWithoutThePassword() throws {
        #expect(try MongoURI("mongodb://ann:secret@db1:27018,db2/shop?authSource=admin").place == "ann@db1:27018 +1/shop")
        #expect(try MongoURI("mongodb+srv://cluster0.example.net").place == "cluster0.example.net")
        #expect(SQLConnection(engine: .postgres, host: "db", port: 5432, database: "app", user: "me", password: "secret").place == "me@db:5432/app")
        #expect(SQLConnection(engine: .redis, host: "cache").place == "cache")
    }

    let fields = [
        MongoCompletion.Field(path: "_id", types: ["ObjectId"]),
        MongoCompletion.Field(path: "address.city", types: ["String"]),
        MongoCompletion.Field(path: "age", types: ["Int32"]),
        MongoCompletion.Field(path: "name", types: ["String"]),
    ]

    @Test func completionOffersFieldsOperatorsAndValues() {
        func labels(_ text: String, _ kind: MongoCompletion.Kind = .filter) -> [String] {
            MongoCompletion.suggestions(text, kind: kind, fields: fields).map(\.label)
        }
        // A key at the top: fields and the root operators; the typed word narrows them.
        #expect(labels("{ ").prefix(4) == ["_id", "address.city", "age", "name"])
        #expect(labels("{ ").contains("$or"))
        #expect(labels("{ na") == ["name"])
        #expect(MongoCompletion.suggestions("{ na", kind: .filter, fields: fields).first?.text == "{ name: ")
        #expect(MongoCompletion.suggestions("{ addr", kind: .filter, fields: fields).first?.text == #"{ "address.city": "#)
        // Empty text starts the object.
        #expect(MongoCompletion.suggestions("ag", kind: .filter, fields: fields).first?.text == "{ age: ")
        // Inside a field's object: its operators.
        #expect(labels("{ age: { $gt") == ["$gt", "$gte"])
        #expect(MongoCompletion.suggestions("{ age: { $in", kind: .filter, fields: fields).first?.text == "{ age: { $in: [")
        // After $or's bracket: fields again.
        #expect(labels(#"{ $or: [{ na"#) == ["name"])
        // A value: the field's own constructor first.
        #expect(labels("{ _id: ").first == "ObjectId")
        #expect(labels("{ _id: ISO") == ["ISODate"])
        // Further keys after a comma.
        #expect(labels(#"{ name: "Ann", ag"#) == ["age"])
        // Projection and sort.
        #expect(labels("{ name: ", .project).prefix(2) == ["1", "0"])
        #expect(labels("{ age: ", .sort) == ["1", "-1"])
        #expect(labels(#"{ name: "{ x"#).isEmpty)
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
