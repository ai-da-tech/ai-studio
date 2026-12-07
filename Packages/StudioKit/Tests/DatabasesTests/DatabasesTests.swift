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

@Test func redisCommandsThatOnlyRead() {
    #expect(RedisSession.readsOnly("  HGETALL user:1"))
    #expect(!RedisSession.readsOnly("DEL user:1"))
    #expect(!RedisSession.readsOnly("CONFIG SET maxmemory 1"))
    #expect(!RedisSession.readsOnly(""))
}

private var sqlHelper: URL {
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../App/DatabaseHelper/sql-helper.js").standardizedFileURL
}

/// `STUDIO_SQL_LIVE` is a PostgreSQL server as `host:port:user:password`, with a scratch table made and dropped here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SQL_LIVE"] != nil))
func postgresWorksThroughTheHelper() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_SQL_LIVE"]!.split(separator: ":").map(String.init)
    let session = try SQLSession(helper: sqlHelper)
    let version = try await session.connect(SQLConnection(engine: .postgres, host: parts[0], port: Int(parts[1]), database: "postgres", user: parts[2], password: parts[3], ssl: false))
    #expect(version.hasPrefix("PostgreSQL"))
    let table = "ai_studio_test_\(UUID().uuidString.prefix(6).lowercased())"
    let made = try await session.query("create table \(table) (id int primary key, name text); insert into \(table) select g, 'n' || g from generate_series(1, 30) g")
    #expect(made.columns.isEmpty)
    #expect(try await session.tree().first { $0.schema == "public" }?.objects.contains { $0.name == table } == true)
    #expect(try await session.columns("public", table).map(\.primaryKey) == [true, false])
    #expect(try await session.indexes("public", table).first?.primary == true)
    var page = SQLSession.Page()
    page.filter = "id > 10"
    page.orderBy = "id desc"
    page.limit = 5
    page.offset = 5
    let rows = try await session.rows("public", table, page)
    #expect(rows.rows.map { $0[0] } == ["25", "24", "23", "22", "21"])
    #expect(rows.total == 20)
    let limited = try await session.query("select * from \(table)", maxRows: 7)
    #expect(limited.rows.count == 7 && limited.truncated)
    #expect(try await session.query("select null::text as x").rows == [[nil]])
    #expect(try await session.query("update \(table) set name = 'x' where id <= 3").affected == 3)
    #expect(try await !session.explain("select * from \(table)").rows.isEmpty)
    await #expect(throws: NodeHelper.Failure.self) { try await session.query("select nope from \(table)") }
    let sleeper = Task { try await session.query("select pg_sleep(30)") }
    try await Task.sleep(for: .milliseconds(500))
    sleeper.cancel()
    await #expect(throws: (any Error).self) { try await sleeper.value }
    _ = try await session.query("drop table \(table)")
    await session.close()
}

/// `STUDIO_REDIS_LIVE` is a Redis server as `host:port`, or `host:port:password`; keys under a scratch prefix are made and deleted here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REDIS_LIVE"] != nil))
func redisWorksOverItsOwnProtocol() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_REDIS_LIVE"]!.split(separator: ":").map(String.init)
    let session = RedisSession()
    let password = parts.count > 2 ? parts[2] : ""
    if !password.isEmpty {
        let refused = RedisSession()
        await #expect(throws: RedisError.self) { try await refused.connect(SQLConnection(engine: .redis, host: parts[0], port: Int(parts[1]), password: "wrong")) }
    }
    #expect(try await session.connect(SQLConnection(engine: .redis, host: parts[0], port: Int(parts[1]), database: "3", password: password)).hasPrefix("Redis"))
    let prefix = "ai-studio-test-\(UUID().uuidString.prefix(6))"
    #expect(try await session.command("HSET \(prefix):h a 1 b \"two words\"") == "(integer) 2")
    _ = try await session.command("ZADD \(prefix):z 2 bob 1 ann")
    _ = try await session.command("SET \(prefix):s hello EX 100")
    var found: [RedisSession.Key] = []
    var cursor = "0"
    repeat {
        let scan = try await session.scan(pattern: "\(prefix):*", cursor: cursor, count: 100)
        found += scan.keys
        cursor = scan.cursor
    } while cursor != "0"
    #expect(Set(found.map(\.type)) == ["hash", "zset", "string"])
    #expect(found.first { $0.type == "string" }!.ttl > 0)
    #expect(try await session.value(of: "\(prefix):h").pairs?.first { $0[0] == "b" }?[1] == "two words")
    #expect(try await session.value(of: "\(prefix):z").pairs == [["ann", "1"], ["bob", "2"]])
    #expect(try await session.value(of: "\(prefix):s").text == "hello")
    _ = try await session.command("RPUSH \(prefix):l x y")
    _ = try await session.command("XADD \(prefix):x * name ann")
    #expect(try await session.value(of: "\(prefix):l").items == ["x", "y"])
    #expect(try await session.value(of: "\(prefix):x").pairs?.first?[1] == #"{"name":"ann"}"#)
    #expect(try await session.command("LRANGE \(prefix):l 0 -1") == "1) \"x\"\n2) \"y\"")
    #expect(try await session.command("SET \(prefix):q 'it\\'s'") == "OK")
    #expect(try await session.command("GET \(prefix):q") == "\"it's\"")
    #expect(try await session.command("GET \(prefix):none") == "(nil)")
    await #expect(throws: RedisError.self) { try await session.command("NOSUCHCOMMAND") }
    async let one = session.value(of: "\(prefix):s")
    async let two = session.value(of: "\(prefix):h")
    #expect(try await (one.text, two.type) == ("hello", "hash"))
    #expect(try await session.info().keys > 0)
    _ = try await session.command("DEL \(prefix):h \(prefix):z \(prefix):s \(prefix):l \(prefix):x \(prefix):q")
    await session.close()
}

@Test func redisRepliesPrintAsRedisCLIPrintsThem() {
    #expect(RESP.split(#"SET k "two words\n" 'it\'s' plain"#) == ["SET", "k", "two words\n", "it's", "plain"])
    #expect(RESP.encode(["GET", "ключ"]) == Data("*2\r\n$3\r\nGET\r\n$8\r\nключ\r\n".utf8))
    let nested = RedisReply.array([.bulk(Data("a".utf8)), .array([.integer(1), .null]), .map([.init(key: .bulk(Data("k".utf8)), value: .double("1.5"))])])
    #expect(RESP.format(nested) == "1) \"a\"\n2) 1) (integer) 1\n   2) (nil)\n3) 1# \"k\" => (double) 1.5")
    #expect(RESP.format(.bulk(Data([0x66, 0xFF, 0x22]))) == #""f\xff\"""#)
    #expect(RESP.format(.array([])) == "(empty array)")
}

@Test func connectionsComeFromTheServersEnvironment() throws {
    let postgres = try #require(SQLConnection.from(environment: ["POSTGRES_HOST": "db", "POSTGRES_PORT": "5433", "POSTGRES_DATABASE": "app", "POSTGRES_USER": "u", "POSTGRES_PASSWORD": "p"]))
    #expect(postgres.connection == SQLConnection(engine: .postgres, host: "db", port: 5433, database: "app", user: "u", password: "p"))
    #expect(!postgres.readOnly)
    let clickhouse = try #require(SQLConnection.from(environment: ["CLICKHOUSE_HOST": "ch", "CLICKHOUSE_USER": "default", "CLICKHOUSE_SECURE": "false"]))
    #expect(clickhouse.connection.engine == .clickhouse && clickhouse.connection.ssl == false && clickhouse.connection.port == nil)
    #expect(clickhouse.readOnly)
    #expect(SQLConnection.from(environment: ["CLICKHOUSE_HOST": "ch", "CLICKHOUSE_ALLOW_WRITE_ACCESS": "true"])?.readOnly == false)
    let redis = try #require(SQLConnection.from(environment: ["REDIS_HOST": "r", "REDIS_DB": "2", "REDIS_PWD": "x"]))
    #expect(redis.connection.engine == .redis && redis.connection.database == "2" && redis.connection.password == "x")
    #expect(SQLConnection.from(environment: ["MDB_MCP_CONNECTION_STRING": "mongodb://x"]) == nil)
}

@Test func jsonLaysOutInItsOrder() throws {
    let node = try #require(JSONNode.parse(#"{"b":1,"a":[true,{}],"c":[]}"#))
    #expect(node.pretty() == "{\n  \"b\": 1,\n  \"a\": [\n    true,\n    {}\n  ],\n  \"c\": []\n}")
}
