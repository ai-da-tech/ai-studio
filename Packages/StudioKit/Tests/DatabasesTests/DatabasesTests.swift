import Databases
import Foundation
import Testing

@Test func jsonKeepsItsKeysInOrder() throws {
    let node = try #require(JSONNode.parse(#"{"b":1,"a":[true,null,"x\"y"],"c":{"d":-1.5e3}}"#))
    guard case .object(let fields) = node else { Issue.record("not an object"); return }
    #expect(fields.map(\.key) == ["b", "a", "c"])
    #expect(node.json == #"{"b":1,"a":[true,null,"x\"y"],"c":{"d":-1.5e3}}"#)
    #expect(JSONNode.parse("{") == nil)
    #expect(JSONNode.parse("[1] x") == nil)
}

@Test func extendedJSONReadsAsMongoshWritesIt() {
    let document = BSONDocument(ejson: #"""
    {"_id":{"$oid":"6b15ad0fc9a752d0333dc97f"},"n":{"$numberInt":"7"},"big":{"$numberLong":"9007199254740993"},
     "price":{"$numberDecimal":"9.99"},"ratio":{"$numberDouble":"0.5"},"at":{"$date":{"$numberLong":"1796083200000"}},
     "tags":["a","b"],"owner":{"name":"Ann"},"id":{"$binary":{"base64":"EjRWeJASNFZ4kBI0VniQEg==","subType":"04"}},
     "re":{"$regularExpression":{"pattern":"^a","options":"i"}},"gone":null}
    """#, shell: "")
    #expect(document.fields.map(\.key) == ["_id", "n", "big", "price", "ratio", "at", "tags", "owner", "id", "re", "gone"])
    #expect(document.fields.map(\.value.kind) == [.objectId, .int32, .int64, .decimal, .double, .date, .array, .document, .binary, .regex, .null])
    #expect(document.fields.map(\.value.summary) == [
        "ObjectId('6b15ad0fc9a752d0333dc97f')", "7", "9007199254740993", "9.99", "0.5", "2026-12-01T00:00:00.000Z",
        "Array (2)", "Object (1)", "UUID('12345678-9012-3456-7890-123456789012')", "/^a/i", "null",
    ])
    #expect(document.idJSON == #"{"$oid":"6b15ad0fc9a752d0333dc97f"}"#)
    #expect(document.idText == "ObjectId('6b15ad0fc9a752d0333dc97f')")
    #expect(document.fields[7].value.children.map(\.key) == ["name"])
    #expect(BSONDocument.columns(of: [document, BSONDocument(ejson: #"{"_id":1,"extra":2}"#, shell: "")]).suffix(2) == ["gone", "extra"])
}

/// Against a real MongoDB with the bundled helper: `STUDIO_MONGO_LIVE=mongodb://127.0.0.1:27017`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoWorksThroughTheHelper() async throws {
    let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../App/MongoHelper/mongo-helper.js").standardizedFileURL
    let session = try MongoSession(helper: script)
    let server = try await session.connect(ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!)
    #expect(server.version != nil)
    let database = "ai_studio_test_\(UUID().uuidString.prefix(6))"
    #expect(try await session.insert(database, "items", documents: "[{ _id: 1, name: 'a', at: ISODate('2026-01-01') }, { _id: 2, name: 'b' }, { _id: 3, name: 'c' }]") == 3)
    var query = MongoSession.Query()
    query.sort = "{ _id: 1 }"
    query.skip = 1
    query.limit = 1
    let page = try await session.find(database, "items", query)
    #expect(page.documents.map(\.idText) == ["2"])
    #expect(page.count == 3)
    let id = try #require(page.documents.first?.idJSON)
    #expect(try await session.replace(database, "items", id: id, with: "{ _id: 2, name: 'B' }"))
    #expect(try await session.find(database, "items", { var q = MongoSession.Query(); q.filter = "{ name: 'B' }"; return q }()).documents.count == 1)
    #expect(try await session.delete(database, "items", id: id))
    #expect(try await session.collections(in: database).map(\.name) == ["items"])
    #expect(try await session.createIndex(database, "items", keys: "{ name: 1 }", options: "") == "name_1")
    #expect(try await session.indexes(database, "items").map(\.name) == ["_id_", "name_1"])
    let schema = try await session.schema(database, "items", filter: "", sampleSize: 100)
    #expect(schema.fields.map(\.path).contains("name"))
    let explain = try await session.explain(database, "items", query)
    #expect(!explain.tree.isEmpty)
    let grouped = try await session.aggregate(database, "items", pipeline: "[{ $count: 'n' }]", limit: 10, maxTimeMS: 5_000)
    #expect(grouped.documents.first?.fields.first?.value.summary == "2")
    await #expect(throws: NodeHelper.Failure.self) { try await session.find(database, "items", { var q = MongoSession.Query(); q.filter = "{ $bad: 1 }"; return q }()) }
    try await session.dropDatabase(database)
    #expect(try await !session.databases().map(\.name).contains(database))
    await session.close()
}
