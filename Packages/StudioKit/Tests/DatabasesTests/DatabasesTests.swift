@testable import Databases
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

/// Against a real MongoDB over its own protocol: `STUDIO_MONGO_LIVE=mongodb://user:password@127.0.0.1:27017`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoWorksOverItsOwnProtocol() async throws {
    let session = MongoSession()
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
    await #expect(throws: MongoError.self) { try await session.find(database, "items", { var q = MongoSession.Query(); q.filter = "{ $bad: 1 }"; return q }()) }
    // Types survive the round trip: a Double that is whole, a long, a decimal, a date.
    #expect(try await session.insert(database, "typed", documents: "{ _id: 'x', d: Double(2), l: NumberLong(5), m: NumberDecimal('1.50'), at: ISODate('2026-01-01T00:00:00Z'), tags: ['a', { k: 1 }] }") == 1)
    let typed = try #require(try await session.find(database, "typed", MongoSession.Query()).documents.first)
    #expect(typed.shell.contains("d: Double(2)") && typed.shell.contains("l: NumberLong(5)") && typed.shell.contains(#"m: NumberDecimal("1.50")"#))
    #expect(typed.shell.contains(#"at: ISODate("2026-01-01T00:00:00.000Z")"#))
    let typedSchema = try await session.schema(database, "typed", filter: "", sampleSize: 10)
    #expect(typedSchema.fields.map(\.path) == ["_id", "at", "d", "l", "m", "tags", "tags.k"])
    #expect(typedSchema.fields.first { $0.path == "d" }?.types.first?.name == "Double")
    let wrong = MongoSession()
    let address = ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!
    if var components = URLComponents(string: address), components.password != nil {
        components.password = "wrong"
        await #expect(throws: MongoError.self) { try await wrong.connect(components.string!) }
    }
    let slow = Task { try await session.aggregate(database, "typed", pipeline: "[{ $match: { $where: 'sleep(3000) || true' } }]", limit: 1, maxTimeMS: 20_000) }
    try await Task.sleep(for: .milliseconds(300))
    let stopped = Date.now
    slow.cancel()
    await #expect(throws: (any Error).self) { try await slow.value }
    #expect(Date.now.timeIntervalSince(stopped) < 2)
    #expect(try await session.find(database, "typed", MongoSession.Query()).documents.count == 1)
    try await session.dropDatabase(database)
    #expect(try await !session.databases().map(\.name).contains(database))
    await session.close()
}

@Test func redisCommandsThatOnlyRead() {
    #expect(RedisSession.readsOnly("  HGETALL user:1"))
    #expect(!RedisSession.readsOnly("DEL user:1"))
    #expect(!RedisSession.readsOnly("CONFIG SET maxmemory 1"))
    #expect(!RedisSession.readsOnly(""))
    #expect(RedisSession.readsOnly("CLUSTER NODES"))
    #expect(RedisSession.readsOnly("sentinel masters"))
    #expect(!RedisSession.readsOnly("CLUSTER FAILOVER"))
    #expect(!RedisSession.readsOnly("SENTINEL FAILOVER shop"))
    #expect(!RedisSession.readsOnly("CLUSTER"))
}

@Test func redisClusterRedirects() {
    #expect(RedisSession.redirect("MOVED 3999 127.0.0.1:6381")! == (false, "127.0.0.1:6381"))
    #expect(RedisSession.redirect("ASK 3999 :7002")! == (true, ":7002"))
    #expect(RedisSession.redirect("ERR unknown command") == nil)
}

/// `STUDIO_REDIS_CLUSTER_LIVE` is a node of a Redis Cluster as `host:port` (scripts/test-databases `up.sh redis-cluster`:
/// 127.0.0.1:17001, keys user:1…300); scratch keys are made and deleted here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REDIS_CLUSTER_LIVE"] != nil))
func redisClusterIsFollowed() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_REDIS_CLUSTER_LIVE"]!.split(separator: ":").map(String.init)
    let session = RedisSession()
    #expect(try await session.connect(SQLConnection(engine: .redis, host: parts[0], port: Int(parts[1]))).hasSuffix("cluster"))
    // Keys on every master: written and read through redirects.
    let prefix = "ai-studio-test-\(UUID().uuidString.prefix(6))"
    for i in 0..<30 { _ = try await session.command("SET \(prefix):\(i) v\(i)") }
    #expect(try await session.command("GET \(prefix):17") == "\"v17\"")
    var found: [RedisSession.Key] = []
    var cursor = "0"
    repeat {
        let scan = try await session.scan(pattern: "\(prefix):*", cursor: cursor, count: 100)
        found += scan.keys
        cursor = scan.cursor
    } while cursor != "0"
    #expect(found.count == 30)
    #expect(try await session.value(of: "\(prefix):3").text == "v3")
    #expect(try await session.info().keys >= 330)
    for i in 0..<30 { _ = try await session.command("DEL \(prefix):\(i)") }
    await session.close()
}

/// `STUDIO_REDIS_SENTINEL_LIVE` is a sentinel as `host:port` watching a master named shop with one replica
/// (scripts/test-databases `up.sh redis-sentinel`: 127.0.0.1:17201). Only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REDIS_SENTINEL_LIVE"] != nil))
func redisSentinelIsRead() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_REDIS_SENTINEL_LIVE"]!.split(separator: ":").map(String.init)
    let session = RedisSession()
    #expect(try await session.connect(SQLConnection(engine: .redis, host: parts[0], port: Int(parts[1]))).hasSuffix("sentinel"))
    let state = try await session.sentinel()
    let shop = try #require(state.masters.first { $0.name == "shop" })
    #expect(shop.flags.contains("master"))
    #expect(shop.quorum == 1)
    #expect(shop.replicas.count == 1)
    #expect(!shop.isDown)
    await session.close()
}

/// `STUDIO_SQL_LIVE` is a PostgreSQL server as `host:port:user:password`, or `…:tls` to go over TLS, with a scratch table made and dropped here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SQL_LIVE"] != nil))
func postgresWorksOverItsOwnProtocol() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_SQL_LIVE"]!.split(separator: ":").map(String.init)
    let refused = SQLSession()
    await #expect(throws: PGError.self) {
        try await refused.connect(SQLConnection(engine: .postgres, host: parts[0], port: Int(parts[1]), database: "postgres", user: parts[2], password: "wrong", ssl: parts.count > 4))
    }
    let session = SQLSession()
    let version = try await session.connect(SQLConnection(engine: .postgres, host: parts[0], port: Int(parts[1]), database: "postgres", user: parts[2], password: parts[3], ssl: parts.count > 4))
    #expect(version.hasPrefix("PostgreSQL"))
    #expect(try await session.query("select ssl from pg_stat_ssl where pid = pg_backend_pid()").rows == [[parts.count > 4 ? "true" : "false"]])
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
    await #expect(throws: PGError.self) { try await session.query("select nope from \(table)") }
    let values = try await session.query("select true, '\\x0102'::bytea, '{\"a\": [1]}'::jsonb, 'Иван'::text, 1.50::numeric, array[1,2]")
    #expect(values.rows == [["true", "\\x0102", #"{"a": [1]}"#, "Иван", "1.50", "{1,2}"]])
    #expect(values.columns.map(\.type) == ["bool", "bytea", "jsonb", "text", "numeric", "_int4"])
    let last = try await session.query("select 1 as one; select 'a;b' as two;")
    #expect(last.columns.map(\.name) == ["two"] && last.rows == [["a;b"]])
    #expect(try await session.query("").columns.isEmpty)
    let started = Date.now
    let sleeper = Task { try await session.query("select pg_sleep(30)") }
    try await Task.sleep(for: .milliseconds(500))
    sleeper.cancel()
    await #expect(throws: (any Error).self) { try await sleeper.value }
    #expect(Date.now.timeIntervalSince(started) < 5)
    #expect(try await session.query("select 42").rows == [["42"]])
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

@Test func clickHouseDetectsErrorWhenTailStartsInsideUTF8Character() throws {
    let error = "\nCode: 123. DB::Exception: query failed"
    let row = "я" + String(repeating: "x", count: 4095 - error.utf8.count)
    try ClickHouseDriver.checkResponseTail(Data(row.utf8))
    #expect(throws: SQLFailure.self) {
        try ClickHouseDriver.checkResponseTail(Data((row + error).utf8))
    }
}

@Test func clickHouseTabSeparatedReadsAsWritten() {
    let body = Data("n\ts\ta\nUInt64\tNullable(String)\tArray(String)\n1\tline\\none\\ttab\t['x','y']\n2\t\\N\t[]\n".utf8)
    let table = ClickHouseDriver.tabSeparated(body)
    #expect(table.columns.map(\.type) == ["UInt64", "Nullable(String)", "Array(String)"])
    #expect(table.rows == [["1", "line\none\ttab", "['x','y']"], ["2", nil, "[]"]])
}

/// `STUDIO_CLICKHOUSE_LIVE` is a ClickHouse HTTP endpoint as `http://user:password@host:port`; a scratch database is made and dropped.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_CLICKHOUSE_LIVE"] != nil))
func clickHouseWorksOverHTTP() async throws {
    let url = URLComponents(string: ProcessInfo.processInfo.environment["STUDIO_CLICKHOUSE_LIVE"]!)!
    let refused = SQLSession()
    await #expect(throws: (any Error).self) {
        try await refused.connect(SQLConnection(engine: .clickhouse, host: url.host!, port: url.port, user: url.user ?? "", password: "wrong", ssl: false))
    }
    let session = SQLSession()
    #expect(try await session.connect(SQLConnection(engine: .clickhouse, host: url.host!, port: url.port, user: url.user ?? "", password: url.password ?? "", ssl: false))
        .hasPrefix("ClickHouse 2"))
    let scratch = "ai_studio_test_\(UUID().uuidString.prefix(6).lowercased())"
    _ = try await session.query("CREATE DATABASE \(scratch)")
    _ = try await session.query("CREATE TABLE \(scratch).people (id UInt32, name Nullable(String), tags Array(String), INDEX n name TYPE bloom_filter GRANULARITY 1) ENGINE = MergeTree ORDER BY id")
    _ = try await session.query("CREATE VIEW \(scratch).named AS SELECT name FROM \(scratch).people")
    let inserted = try await session.query("INSERT INTO \(scratch).people VALUES (1, 'Ann', ['a']), (2, NULL, []), (3, 'tab\there', ['b','c']);")
    #expect(inserted.affected == 3)
    let tree = try await session.tree()
    #expect(tree.first { $0.schema == scratch }?.objects.map(\.name) == ["named", "people"])
    #expect(tree.first { $0.schema == scratch }?.objects.first?.kind == .view)
    let columns = try await session.columns(scratch, "people")
    #expect(columns.map(\.name) == ["id", "name", "tags"])
    #expect(columns[0].primaryKey && columns[1].nullable)
    #expect(try await session.indexes(scratch, "people").map(\.name) == ["PRIMARY KEY", "n"])
    var page = SQLSession.Page()
    page.filter = "WHERE id > 1"
    page.orderBy = "id DESC"
    page.limit = 1
    let rows = try await session.rows(scratch, "people", page)
    #expect(rows.rows == [["3", "tab\there", "['b','c']"]])
    #expect(rows.total == 2)
    let capped = try await session.query("SELECT number FROM system.numbers LIMIT 5000", maxRows: 10)
    #expect(capped.rows.count == 10 && capped.truncated)
    let parameters = try await session.query("SELECT 1 + 1 AS two, 'a+b' AS plus")
    #expect(parameters.rows == [["2", "a+b"]])
    #expect(try await session.explain("SELECT * FROM \(scratch).people").rows.isEmpty == false)
    await #expect(throws: SQLFailure.self) { try await session.query("SELECT * FROM \(scratch).missing") }
    let slow = Task { try await session.query("SELECT sleep(3), number FROM system.numbers LIMIT 1") }
    try await Task.sleep(for: .milliseconds(300))
    slow.cancel()
    await #expect(throws: (any Error).self) { try await slow.value }
    _ = try await session.query("DROP DATABASE \(scratch)")
    await session.close()
}

/// `STUDIO_MYSQL_LIVE` is a MySQL or MariaDB server as `host:port:user:password`, or `…:tls` to go over TLS; a scratch
/// database is made and dropped.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MYSQL_LIVE"] != nil))
func mySQLWorksOverItsOwnProtocol() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_MYSQL_LIVE"]!.split(separator: ":").map(String.init)
    func connection(_ password: String) -> SQLConnection {
        SQLConnection(engine: .mysql, host: parts[0], port: Int(parts[1]), user: parts[2], password: password, ssl: parts.count > 4)
    }
    await #expect(throws: MySQLError.self) { try await SQLSession().connect(connection("wrong")) }
    let session = SQLSession()
    #expect(try await session.connect(connection(parts[3])).hasPrefix("MySQL "))
    #expect(try await session.query("SHOW SESSION STATUS LIKE 'Ssl_cipher'").rows.first?[1]?.isEmpty == (parts.count <= 4))
    let scratch = "ai_studio_test_\(UUID().uuidString.prefix(6).lowercased())"
    let made = try await session.query("""
        CREATE DATABASE \(scratch); CREATE TABLE \(scratch).people (id INT PRIMARY KEY, name VARCHAR(40), born DATE, score DECIMAL(6,2),
        data JSON, raw VARBINARY(8), UNIQUE KEY by_name (name)); CREATE VIEW \(scratch).named AS SELECT name FROM \(scratch).people
        """)
    #expect(made.columns.isEmpty)
    #expect(try await session.query("INSERT INTO \(scratch).people VALUES (1, 'Ann', '1990-05-01', 12.50, '{\"a\": 1}', 0x0102), (2, NULL, NULL, NULL, NULL, NULL), (3, 'Иван', '2001-01-31', 7.00, '[]', '')").affected == 3)
    let tree = try await session.tree()
    #expect(tree.first { $0.schema == scratch }?.objects.map(\.name) == ["named", "people"])
    let columns = try await session.columns(scratch, "people")
    #expect(columns.map(\.name) == ["id", "name", "born", "score", "data", "raw"] && columns[0].primaryKey && columns[1].nullable)
    #expect(try await session.indexes(scratch, "people").map(\.name) == ["by_name", "PRIMARY"])
    var page = SQLSession.Page()
    page.filter = "where id > 1"
    page.orderBy = "id"
    let rows = try await session.rows(scratch, "people", page)
    #expect(rows.rows.map(\.[0]) == ["2", "3"] && rows.total == 2)
    #expect(rows.rows[0][1] == nil && rows.rows[1][1] == "Иван")
    let one = try await session.query("SELECT * FROM \(scratch).people WHERE id = 1")
    #expect(one.rows == [["1", "Ann", "1990-05-01", "12.50", #"{"a": 1}"#, "\\x0102"]])
    #expect(one.columns.map(\.type).prefix(4) == ["int", "varchar", "date", "decimal"])
    let last = try await session.query("SELECT 1 AS a; SELECT 'x;y' AS b")
    #expect(last.columns.map(\.name) == ["b"] && last.rows == [["x;y"]])
    let started = Date.now
    let capped = try await session.query("SELECT a.n FROM (SELECT 1 n UNION SELECT 2 UNION SELECT 3) a, information_schema.columns b, information_schema.columns c", maxRows: 5)
    #expect(capped.rows.count == 5 && capped.truncated)
    #expect(Date.now.timeIntervalSince(started) < 10)
    #expect(try await session.query("SELECT 42").rows == [["42"]])
    await #expect(throws: MySQLError.self) { try await session.query("SELECT nope FROM \(scratch).people") }
    #expect(try await !session.explain("SELECT * FROM \(scratch).people").rows.isEmpty)
    let sleeper = Task { try await session.query("SELECT SLEEP(30)") }
    try await Task.sleep(for: .milliseconds(500))
    let cancelled = Date.now
    sleeper.cancel()
    await #expect(throws: (any Error).self) { try await sleeper.value }
    #expect(Date.now.timeIntervalSince(cancelled) < 5)
    #expect(try await session.query("SELECT 'after'").rows == [["after"]])
    _ = try await session.query("DROP DATABASE \(scratch)")
    await session.close()
}

/// Needs STUDIO_MSSQL_LIVE=host:port:user:password[:tls].
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MSSQL_LIVE"] != nil))
func sqlServerWorksOverTDS() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_MSSQL_LIVE"]!.split(separator: ":").map(String.init)
    func connection(_ password: String, database: String = "") -> SQLConnection {
        SQLConnection(engine: .mssql, host: parts[0], port: Int(parts[1]), database: database, user: parts[2], password: password, ssl: parts.count > 4 ? true : nil)
    }
    await #expect(throws: TDSError.self) { try await SQLSession().connect(connection("wrong")) }
    let scratch = "ai_studio_test_\(UUID().uuidString.prefix(6).lowercased())"
    let setup = SQLSession()
    #expect(try await setup.connect(connection(parts[3])).hasPrefix("SQL Server "))
    #expect(try await setup.query("SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID").rows == [["TRUE"]])
    _ = try await setup.query("CREATE DATABASE \(scratch)")
    await setup.close()

    let session = SQLSession()
    _ = try await session.connect(connection(parts[3], database: scratch))
    _ = try await session.query("""
        CREATE TABLE people (id INT PRIMARY KEY, name NVARCHAR(40), born DATE, score DECIMAL(6,2), note VARCHAR(20) COLLATE Cyrillic_General_CI_AS,
        raw VARBINARY(8), big NVARCHAR(MAX), seen DATETIME2(3), at DATETIMEOFFSET(0), cash MONEY, ok BIT, ratio FLOAT, guid UNIQUEIDENTIFIER, old DATETIME);
        CREATE UNIQUE INDEX by_name ON people (name);
        """)
    _ = try await session.query("CREATE VIEW named AS SELECT name FROM people")
    let inserted = try await session.query("""
        INSERT INTO people VALUES (1, N'Ann', '1990-05-01', 12.5, N'Привет', 0x0102, REPLICATE(CAST(N'я' AS NVARCHAR(MAX)), 5000), '2026-12-07 10:20:30.123',
          '2026-12-07 10:20:30 +03:00', -12.3456, 1, 0.1, '6F9619FF-8B86-D011-B42D-00C04FC964FF', '2026-01-02 03:04:05.007'),
        (2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), (3, N'Иван', '2001-01-31', -7, 'x', 0x, N'', NULL, NULL, 0, 0, 1e300, NULL, NULL)
        """)
    #expect(inserted.affected == 3)
    #expect(try await session.tree().first { $0.schema == "dbo" }?.objects.map(\.name) == ["named", "people"])
    let columns = try await session.columns("dbo", "people")
    #expect(columns.prefix(2).map(\.type) == ["int", "nvarchar(40)"] && columns[0].primaryKey && columns[1].nullable && columns[6].type == "nvarchar(max)")
    #expect(try await session.indexes("dbo", "people").map { [$0.name, String($0.unique), String($0.primary)] }.first { $0[0] == "by_name" } == ["by_name", "true", "false"])
    var page = SQLSession.Page()
    page.filter = "where id > 1"
    page.orderBy = "id"
    let rows = try await session.rows("dbo", "people", page)
    #expect(rows.rows.map(\.[0]) == ["2", "3"] && rows.total == 2)
    #expect(rows.rows[0].dropFirst().allSatisfy { $0 == nil } && rows.rows[1][1] == "Иван" && rows.rows[1][3] == "-7.00")
    #expect(rows.rows[1][5] == "\\x" && rows.rows[1][6] == "" && rows.rows[1][11] == "1e+300")
    let one = try await session.query("SELECT * FROM people WHERE id = 1")
    let row = try #require(one.rows.first)
    #expect(Array(row.prefix(6)) == ["1", "Ann", "1990-05-01", "12.50", "Привет", "\\x0102"])
    #expect(row[6] == String(repeating: "я", count: 5000))
    #expect(Array(row.dropFirst(7)) == ["2026-12-07 10:20:30.123", "2026-12-07 10:20:30 +03:00", "-12.3456", "true", "0.1",
                                        "6F9619FF-8B86-D011-B42D-00C04FC964FF", "2026-01-02 03:04:05.007"])
    #expect(one.columns.map(\.type) == ["int", "nvarchar(40)", "date", "decimal(6, 2)", "varchar(20)", "varbinary(8)", "nvarchar(max)",
                                        "datetime2(3)", "datetimeoffset(0)", "money", "bit", "float", "uniqueidentifier", "datetime"])
    let last = try await session.query("SELECT 1 AS a; SELECT 'x;y' AS b")
    #expect(last.columns.map(\.name) == ["b"] && last.rows == [["x;y"]])
    let started = Date.now
    let capped = try await session.query("SELECT a.object_id FROM sys.all_objects a CROSS JOIN sys.all_objects b", maxRows: 5)
    #expect(capped.rows.count == 5 && capped.truncated)
    #expect(Date.now.timeIntervalSince(started) < 10)
    #expect(try await session.query("SELECT 42").rows == [["42"]])
    await #expect(throws: TDSError.self) { try await session.query("SELECT nope FROM people") }
    _ = try await session.query("BEGIN TRANSACTION; INSERT INTO people (id, name) VALUES (4, N'Tx')")
    #expect(try await session.query("SELECT COUNT(*) FROM people").rows == [["4"]])
    _ = try await session.query("ROLLBACK")
    #expect(try await session.query("SELECT COUNT(*) FROM people").rows == [["3"]])
    #expect(try await session.explain("SELECT * FROM people WHERE id = 1").rows.contains { $0.contains { $0?.contains("Clustered Index Seek") == true } })
    #expect(try await session.query("SELECT COUNT(*) FROM people").rows == [["3"]])
    let sleeper = Task { try await session.query("WAITFOR DELAY '00:00:30'") }
    try await Task.sleep(for: .milliseconds(500))
    let cancelled = Date.now
    sleeper.cancel()
    await #expect(throws: (any Error).self) { try await sleeper.value }
    #expect(Date.now.timeIntervalSince(cancelled) < 5)
    #expect(try await session.query("SELECT 'after'").rows == [["after"]])
    await session.close()

    let cleanup = SQLSession()
    _ = try await cleanup.connect(connection(parts[3]))
    _ = try await cleanup.query("DROP DATABASE \(scratch)")
    await cleanup.close()
}

/// `STUDIO_REDIS_TLS` is a Redis that speaks only TLS and wants a client certificate, as `host:port:password|folder`,
/// the folder holding `ca.crt`, `client.crt` with `client.key` (RSA) and `client-ec.crt` with `client-ec.key`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REDIS_TLS"] != nil))
func redisOverTLSWithTheClientsCertificate() async throws {
    let setting = ProcessInfo.processInfo.environment["STUDIO_REDIS_TLS"]!.split(separator: "|").map(String.init)
    let parts = setting[0].split(separator: ":").map(String.init)
    let folder = setting[1]
    func environment(_ extra: [String: String]) -> [String: String] {
        ["REDIS_HOST": parts[0], "REDIS_PORT": parts[1], "REDIS_PWD": parts[2], "REDIS_SSL": "true"].merging(extra) { $1 }
    }
    func connect(_ extra: [String: String]) async throws -> String {
        let session = RedisSession()
        defer { Task { await session.close() } }
        let version = try await session.connect(SQLConnection.from(environment: environment(extra))!.connection)
        #expect(try await session.command("PING") == "PONG")
        return version
    }
    let ca = "\(folder)/ca.crt"
    // The server's authority and an RSA client certificate; then an EC one; then no check of the server.
    #expect(try await connect(["REDIS_SSL_CA_CERTS": ca, "REDIS_SSL_CERTFILE": "\(folder)/client.crt", "REDIS_SSL_KEYFILE": "\(folder)/client.key"]).hasPrefix("Redis"))
    #expect(try await connect(["REDIS_SSL_CA_PATH": ca, "REDIS_SSL_CERTFILE": "\(folder)/client-ec.crt", "REDIS_SSL_KEYFILE": "\(folder)/client-ec.key"]).hasPrefix("Redis"))
    #expect(try await connect(["REDIS_SSL_CERT_REQS": "none", "REDIS_SSL_CERTFILE": "\(folder)/client.crt", "REDIS_SSL_KEYFILE": "\(folder)/client.key"]).hasPrefix("Redis"))
    // Turned away: the system doesn't know the authority; no client certificate.
    await #expect(throws: (any Error).self) { try await connect(["REDIS_SSL_CERTFILE": "\(folder)/client.crt", "REDIS_SSL_KEYFILE": "\(folder)/client.key"]) }
    await #expect(throws: (any Error).self) { try await connect(["REDIS_SSL_CA_CERTS": ca]) }
}
