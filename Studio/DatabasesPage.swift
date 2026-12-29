import AgentKit
import AppKit
import Databases
import Kafka
import MCPKit
import Observation
import RabbitMQ
import S3
import Store
import StudioArt
import SwiftUI
import Terminals
import Vault

/// What the Databases page shows: a SQL server's console, or a MongoDB collection.
enum DatabaseItem: Hashable {
    case console(server: String)
    case table(server: String, name: String)
    case collection(server: String, database: String, name: String)
    /// A collection of a MongoDB the page reaches with its own helper.
    case mongo(connection: String, database: String, collection: String)
    /// A MongoDB's mongosh console.
    case mongoShell(connection: String)
    /// A database server's Overview page: its numbers and charts, cluster and what runs now.
    case server(connection: String)
    /// A MongoDB's users and roles.
    case mongoUsers(connection: String)
    /// A replica set's oplog, and a MongoDB's profiler.
    case mongoOplog(connection: String)
    case mongoProfiler(connection: String)
    /// A sharded cluster's sharding: balancer, sharded collections, shards, primaries.
    case mongoSharding(connection: String)
    /// A replica set's members, elections and configuration.
    case mongoReplicaSet(connection: String)
    /// A SQL database's console and tables, and a Redis's keys, through the helper.
    case sqlConsole(connection: String)
    case sqlTable(connection: String, schema: String, table: String)
    /// A SQL database's users and roles.
    case sqlUsers(connection: String)
    /// A PostgreSQL's or MySQL's replication.
    case sqlReplication(connection: String)
    case redis(connection: String)
    /// A Redis's users, as its ACL keeps them.
    case redisUsers(connection: String)
    /// A bucket of an S3 the page reaches with its server's key.
    case s3(connection: String, bucket: String)
    /// A RabbitMQ's queues or exchanges, through its management API.
    case rabbit(connection: String, part: RabbitPart)

    enum RabbitPart: Hashable { case queues, exchanges }
    /// A Kafka cluster's topics or consumer groups, through its own protocol.
    case kafka(connection: String, part: KafkaPart)

    enum KafkaPart: Hashable { case topics, groups }
    /// A KV mount of a Vault.
    case vault(connection: String, mount: String)

    var server: String {
        switch self {
        case .console(let server), .table(let server, _), .collection(let server, _, _), .mongo(let server, _, _), .mongoShell(let server), .server(let server), .mongoUsers(let server), .mongoOplog(let server), .mongoProfiler(let server), .mongoSharding(let server), .mongoReplicaSet(let server),
             .sqlConsole(let server), .sqlTable(let server, _, _), .sqlUsers(let server), .sqlReplication(let server), .redis(let server), .redisUsers(let server), .s3(let server, _), .rabbit(let server, _), .kafka(let server, _), .vault(let server, _): server
        }
    }
}

/// A console's or a collection's state, kept while the user goes between them.
@MainActor
@Observable
final class DatabaseTarget {
    var query = ""
    var filter = ""
    var sort = ""
    var projection = ""
    var limit = 50
    var pipeline = "[\n  { $match: {} }\n]"
    var aggregating = false
    private(set) var outcome: QueryOutcome?
    private(set) var took: Duration?
    private(set) var count: Int?
    private(set) var isRunning = false
    private var running: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> QueryOutcome) {
        running?.cancel()
        isRunning = true
        let clock = ContinuousClock()
        let start = clock.now
        running = Task {
            let outcome = await work()
            guard !Task.isCancelled else { return }
            self.outcome = outcome
            took = clock.now - start
            isRunning = false
        }
    }

    func cancel() {
        running?.cancel()
        running = nil
        isRunning = false
    }

    func setCount(_ count: Int?) { self.count = count }
}

/// A connection of the Databases navigator, whatever its kind.
enum DatabaseConnection {
    case mongo(MongoBrowser)
    case sql(SQLBrowser)
    case redis(RedisBrowser)
    case storage(S3Browser)
    case broker(RabbitBrowser)
    case stream(KafkaBrowser)
    case vault(VaultBrowser)

    @MainActor var name: String {
        switch self {
        case .mongo(let browser): browser.name
        case .sql(let browser): browser.name
        case .redis(let browser): browser.name
        case .storage(let browser): browser.name
        case .broker(let browser): browser.name
        case .stream(let browser): browser.name
        case .vault(let browser): browser.name
        }
    }

    @MainActor var place: String? {
        switch self {
        case .mongo(let browser): (try? MongoURI(browser.connection.uri))?.place
        case .sql(let browser): browser.entry.connection.place
        case .redis(let browser): browser.entry.connection.place
        case .storage(let browser): browser.entry.connection.place
        case .broker(let browser): browser.entry.connection.place
        case .stream(let browser): browser.entry.connection.place
        case .vault(let browser): browser.place
        }
    }

    var icon: String {
        switch self {
        case .mongo: "leaf"
        case .sql: "cylinder.split.1x2"
        case .redis: "memorychip"
        case .storage: "externaldrive"
        case .broker: "tray.2"
        case .stream: "wave.3.right"
        case .vault: "lock.shield"
        }
    }
}

/// The project's databases, found among its MCP servers, with what has been read of them.
@MainActor
@Observable
final class ProjectDatabases {
    /// What the page shows; a connection it is under opens in the navigator, so the pick shows there.
    var selection: DatabaseItem? {
        didSet { if let selection { NavigatorFolding.shared.set("db", selection.server, open: true) } }
    }
    private(set) var tables: [String: [String]] = [:]
    private(set) var databases: [String: [String]] = [:]
    private(set) var collections: [String: [String]] = [:]
    private(set) var errors: [String: String] = [:]
    private var targets: [DatabaseItem: DatabaseTarget] = [:]
    /// The project's MongoDBs, through the helper, in the order of its servers.
    private(set) var mongo: [MongoBrowser] = []
    /// The project's SQL databases and Redises, through the other helper.
    private(set) var sql: [SQLBrowser] = []

    /// The Mongo or SQL dump or restore running in its sheet; nil closes it.
    var job: TerminalSession? {
        get { mongo.lazy.compactMap(\.job).first ?? sql.lazy.compactMap(\.job).first }
        set {
            guard newValue == nil else { return }
            for browser in mongo { browser.job = nil }
            for browser in sql { browser.job = nil }
        }
    }

    func close(_ job: TerminalSession) {
        for browser in mongo where browser.job?.id == job.id { browser.job = nil }
        for browser in sql where browser.job?.id == job.id { browser.job = nil }
    }

    /// A MongoDB's sheet for its databases and collections, with the connection it is on; nil closes it.
    var managing: MongoManagingSheet? {
        get { mongo.lazy.compactMap { browser in browser.managing.map { MongoManagingSheet(browser: browser, what: $0) } }.first }
        set { if newValue == nil { for browser in mongo { browser.managing = nil } } }
    }

    /// What a Mongo or SQL connection has to tell the user; nil once it is read.
    var message: String? {
        get { mongo.lazy.compactMap(\.message).first ?? sql.lazy.compactMap(\.message).first }
        set {
            guard newValue == nil else { return }
            for browser in mongo { browser.message = nil }
            for browser in sql { browser.message = nil }
        }
    }
    private(set) var redis: [RedisBrowser] = []
    /// The project's S3s, reached directly with their servers' keys.
    private(set) var storage: [S3Browser] = []
    /// The project's RabbitMQs, through their management APIs.
    private(set) var brokers: [RabbitBrowser] = []
    /// The project's Kafka clusters.
    private(set) var streams: [KafkaBrowser] = []
    /// The project's Vaults.
    private(set) var vaults: [VaultBrowser] = []

    /// Every connection, kind after kind, as the project lists them.
    var connections: [DatabaseConnection] {
        mongo.map(DatabaseConnection.mongo) + sql.map(DatabaseConnection.sql) + redis.map(DatabaseConnection.redis)
            + storage.map(DatabaseConnection.storage) + brokers.map(DatabaseConnection.broker) + streams.map(DatabaseConnection.stream)
            + vaults.map(DatabaseConnection.vault)
    }

    /// Names of the servers the page reaches itself; their MCP servers aren't listed again.
    var reachedByHelpers: Set<String> {
        Set(mongo.map(\.name) + sql.map(\.name) + redis.map(\.name) + storage.map(\.name) + brokers.map(\.name) + streams.map(\.name) + vaults.map(\.name))
    }

    /// Keeps a browser for each S3: new ones list their buckets, gone or changed ones are dropped.
    func sync(storage connections: [ProjectMCP.StorageConnection]) {
        let kept = storage.filter { connections.contains($0.entry) }
        disconnected.subtract(Set(storage.map(\.name)).subtracting(kept.map(\.name)))
        storage = connections.map { entry in kept.first { $0.entry == entry } ?? S3Browser(entry) }
        for browser in storage where browser.buckets.isEmpty && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                // `-StudioDatabase name/bucket` opens that bucket.
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase"), wanted.hasPrefix(browser.name + "/") {
                    selection = .s3(connection: browser.name, bucket: String(wanted.dropFirst(browser.name.count + 1)))
                }
                #endif
            }
        }
    }

    func storageBrowser(_ name: String) -> S3Browser? { storage.first { $0.name == name } }

    /// Keeps a browser for each Vault: new ones sign in with the token they have and list their mounts.
    func sync(vaults connections: [ProjectMCP.VaultEntry]) {
        let kept = vaults.filter { connections.contains($0.entry) }
        disconnected.subtract(Set(vaults.map(\.name)).subtracting(kept.map(\.name)))
        vaults = connections.map { entry in kept.first { $0.entry == entry } ?? vaultBrowser(for: entry) }
        for browser in vaults where browser.mounts.isEmpty && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                defer { revealWaitingVault() }
                #if DEBUG
                // `-StudioDatabase name/mount` opens that mount.
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase"), wanted.hasPrefix(browser.name + "/") {
                    selection = .vault(connection: browser.name, mount: String(wanted.dropFirst(browser.name.count + 1)))
                }
                #endif
                if case .vault(browser.name, "")? = selection, let mount = browser.mounts.first {
                    selection = .vault(connection: browser.name, mount: mount.path)
                }
            }
        }
    }

    func vaultBrowser(_ name: String) -> VaultBrowser? { vaults.first { $0.name == name } }

    /// A new browser for a Vault, which opens its first mount once signed in.
    private func vaultBrowser(for entry: ProjectMCP.VaultEntry) -> VaultBrowser {
        let browser = VaultBrowser(entry)
        browser.signedIn = { [weak self, weak browser] in
            guard let self, let browser, case .vault(browser.name, "")? = selection else { return }
            if vaultToReveal?.vault == browser.name { return revealWaitingVault() }
            guard let mount = browser.mounts.first else { return }
            selection = .vault(connection: browser.name, mount: mount.path)
        }
        return browser
    }

    /// A secret another page asked to show, until its Vault has listed its mounts.
    private var vaultToReveal: (vault: String, path: String)?

    /// Shows a secret of a Vault by its full path (mount first), as the Kubernetes page's ExternalSecrets ask.
    func revealVault(_ name: String, path: String) {
        vaultToReveal = (name, path)
        revealWaitingVault()
    }

    private func revealWaitingVault() {
        guard let wanted = vaultToReveal, let browser = vaultBrowser(wanted.vault) else { return }
        guard browser.state == .connected else {
            // Signed out, the Vault's sign-in shows; the secret waits for it.
            if case .signedOut = browser.state { selection = .vault(connection: browser.name, mount: "") }
            return
        }
        vaultToReveal = nil
        guard let mount = browser.mounts.filter({ wanted.path.hasPrefix($0.path) }).max(by: { $0.path.count < $1.path.count }) else {
            selection = .vault(connection: browser.name, mount: browser.mounts.first?.path ?? "")
            return
        }
        selection = .vault(connection: browser.name, mount: mount.path)
        let state = browser.state(of: mount)
        Task { await state.reveal(String(wanted.path.dropFirst(mount.path.count))) }
    }

    /// Keeps a browser for each RabbitMQ, as for S3.
    func sync(brokers connections: [ProjectMCP.QueueConnection]) {
        let kept = brokers.filter { connections.contains($0.entry) }
        disconnected.subtract(Set(brokers.map(\.name)).subtracting(kept.map(\.name)))
        brokers = connections.map { entry in kept.first { $0.entry == entry } ?? RabbitBrowser(entry) }
        for browser in brokers where browser.overview == nil && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                // `-StudioDatabase name/exchanges` opens the exchanges; `-StudioRabbitPick queue` picks one and peeks.
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase"), wanted.hasPrefix(browser.name + "/") {
                    selection = .rabbit(connection: browser.name, part: wanted.hasSuffix("/exchanges") ? .exchanges : .queues)
                }
                if let pick = UserDefaults.standard.string(forKey: "StudioRabbitPick") {
                    browser.pickedQueue = browser.queues.first { $0.name == pick }?.id
                    browser.pickedExchange = browser.exchanges.first { $0.name == pick }?.id
                    if browser.pickedQueue != nil { await browser.peek(3) }
                }
                #endif
            }
        }
    }

    func rabbitBrowser(_ name: String) -> RabbitBrowser? { brokers.first { $0.name == name } }

    /// Keeps a browser for each Kafka cluster, as for RabbitMQ.
    func sync(streams connections: [ProjectMCP.StreamConnection]) {
        let kept = streams.filter { connections.contains($0.entry) }
        disconnected.subtract(Set(streams.map(\.name)).subtracting(kept.map(\.name)))
        streams = connections.map { entry in kept.first { $0.entry == entry } ?? KafkaBrowser(entry) }
        for browser in streams where browser.cluster == nil && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                // `-StudioDatabase name/groups` opens the groups; `-StudioKafkaPick name` opens a topic or picks a group.
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase"), wanted.hasPrefix(browser.name + "/") {
                    selection = .kafka(connection: browser.name, part: wanted.hasSuffix("/groups") ? .groups : .topics)
                }
                if let pick = UserDefaults.standard.string(forKey: "StudioKafkaPick") {
                    if browser.topic(pick) != nil { browser.openTopic = pick } else { browser.pickedGroup = pick }
                }
                #endif
            }
        }
    }

    func kafkaBrowser(_ name: String) -> KafkaBrowser? { streams.first { $0.name == name } }

    /// Keeps a browser for each SQL database and Redis, as `sync` does for MongoDB.
    func sync(helpers connections: [ProjectMCP.HelperConnection]) {
        let databases = connections.filter { $0.connection.engine != .redis }
        let keyStores = connections.filter { $0.connection.engine == .redis }
        for browser in sql where !databases.contains(browser.entry) { browser.close() }
        for browser in redis where !keyStores.contains(browser.entry) { browser.close() }
        let keptSQL = sql.filter { databases.contains($0.entry) }
        let keptRedis = redis.filter { keyStores.contains($0.entry) }
        disconnected.subtract(Set(sql.map(\.name)).subtracting(keptSQL.map(\.name)))
        sql = databases.map { entry in keptSQL.first { $0.entry == entry } ?? SQLBrowser(entry) }
        disconnected.subtract(Set(redis.map(\.name)).subtracting(keptRedis.map(\.name)))
        redis = keyStores.map { entry in keptRedis.first { $0.entry == entry } ?? RedisBrowser(entry) }
        for browser in sql where browser.session == nil && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                // `-StudioDatabase name` opens that database's console, `name/schema.table` that table.
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase") {
                    if wanted == browser.name { selection = .sqlConsole(connection: browser.name) }
                    // `name/overview` opens its Overview page.
                    if wanted == browser.name + "/overview" { selection = .server(connection: browser.name) }
                    // `name/users` its Users & Roles.
                    if wanted == browser.name + "/users" { selection = .sqlUsers(connection: browser.name) }
                    if wanted == browser.name + "/replication" { selection = .sqlReplication(connection: browser.name) }
                    if !["/users", "/replication"].contains(where: { wanted == browser.name + $0 }), wanted.hasPrefix(browser.name + "/"), let dot = wanted.lastIndex(of: ".") {
                        let schema = wanted[wanted.index(wanted.startIndex, offsetBy: browser.name.count + 1)..<dot]
                        selection = .sqlTable(connection: browser.name, schema: String(schema), table: String(wanted[wanted.index(after: dot)...]))
                    }
                }
                #endif
            }
        }
        for browser in redis where browser.session == nil && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                if UserDefaults.standard.string(forKey: "StudioDatabase") == browser.name { selection = .redis(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == browser.name + "/overview" { selection = .server(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == browser.name + "/users" { selection = .redisUsers(connection: browser.name) }
                #endif
            }
        }
    }

    func sqlBrowser(_ name: String) -> SQLBrowser? { sql.first { $0.name == name } }

    /// Why the connection `name` didn't connect, whichever kind it is; nil while it connects or once it has.
    func failure(of name: String) -> String? {
        if let browser = browser(name), case .failed(let message) = browser.state { return message }
        if let browser = sqlBrowser(name), case .failed(let message) = browser.state { return message }
        if let browser = redisBrowser(name), case .failed(let message) = browser.state { return message }
        if let browser = storageBrowser(name), case .failed(let message) = browser.state { return message }
        if let browser = rabbitBrowser(name), case .failed(let message) = browser.state { return message }
        if let browser = kafkaBrowser(name), case .failed(let message) = browser.state { return message }
        if let browser = vaultBrowser(name), case .failed(let message) = browser.state { return message }
        return nil
    }

    /// Connections the user disconnected: closed, left out of `sync`'s connecting, until `connectAgain`.
    private(set) var disconnected: Set<String> = []

    /// Closes the connection `name` and puts a fresh, unconnected browser in its place, so nothing of it is read or
    /// kept open — Kafka's and Vault's background reads stop with the old one.
    func disconnect(_ name: String) {
        guard reachedByHelpers.contains(name) else { return }
        disconnected.insert(name)
        if selection?.server == name { selection = nil }
        if let index = mongo.firstIndex(where: { $0.name == name }) {
            mongo[index].close()
            mongo[index] = MongoBrowser(mongo[index].connection)
        } else if let index = sql.firstIndex(where: { $0.name == name }) {
            sql[index].close()
            sql[index] = SQLBrowser(sql[index].entry)
        } else if let index = redis.firstIndex(where: { $0.name == name }) {
            redis[index].close()
            redis[index] = RedisBrowser(redis[index].entry)
        } else if let index = storage.firstIndex(where: { $0.name == name }) {
            storage[index] = S3Browser(storage[index].entry)
        } else if let index = brokers.firstIndex(where: { $0.name == name }) {
            brokers[index] = RabbitBrowser(brokers[index].entry)
        } else if let index = streams.firstIndex(where: { $0.name == name }) {
            streams[index] = KafkaBrowser(streams[index].entry)
        } else if let index = vaults.firstIndex(where: { $0.name == name }) {
            vaults[index] = vaultBrowser(for: vaults[index].entry)
        }
    }

    /// Connects a disconnected connection again.
    func connectAgain(_ name: String) async {
        disconnected.remove(name)
        await reconnect(name)
        if selection == nil, !disconnected.contains(name) { selection = firstPlace(of: name) }
    }

    func overview(of name: String) -> DatabaseItem? {
        if sqlBrowser(name)?.session != nil || redisBrowser(name)?.session != nil {
            return .server(connection: name)
        }
        return firstPlace(of: name)
    }

    /// Where a connection opens when it is connected by hand.
    private func firstPlace(of name: String) -> DatabaseItem? {
        if browser(name)?.session != nil { return .server(connection: name) }
        if sqlBrowser(name)?.session != nil { return .sqlConsole(connection: name) }
        if redisBrowser(name)?.session != nil { return .redis(connection: name) }
        if let bucket = storageBrowser(name)?.buckets.first { return .s3(connection: name, bucket: bucket.name) }
        if rabbitBrowser(name) != nil { return .rabbit(connection: name, part: .queues) }
        if kafkaBrowser(name) != nil { return .kafka(connection: name, part: .topics) }
        if let browser = vaultBrowser(name) { return .vault(connection: name, mount: browser.mounts.first?.path ?? "") }
        return nil
    }

    /// Connects `name` again after it failed.
    func reconnect(_ name: String) async {
        if let browser = browser(name) { await browser.connect() }
        else if let browser = sqlBrowser(name) { await browser.connect() }
        else if let browser = redisBrowser(name) { await browser.connect() }
        else if let browser = storageBrowser(name) { await browser.connect() }
        else if let browser = rabbitBrowser(name) { await browser.connect() }
        else if let browser = kafkaBrowser(name) { await browser.reconnect() }
        else if let browser = vaultBrowser(name) { await browser.connect() }
    }
    func redisBrowser(_ name: String) -> RedisBrowser? { redis.first { $0.name == name } }

    /// Keeps a browser for each MongoDB connection: new ones connect, gone or changed ones close.
    func sync(_ connections: [ProjectMCP.MongoConnection]) {
        let kept = mongo.filter { connections.contains($0.connection) }
        for browser in mongo where !connections.contains(browser.connection) { browser.close() }
        disconnected.subtract(Set(mongo.map(\.name)).subtracting(kept.map(\.name)))
        mongo = connections.map { connection in kept.first { $0.connection == connection } ?? MongoBrowser(connection) }
        for browser in mongo where browser.session == nil && !disconnected.contains(browser.name) {
            Task {
                await browser.connect()
                #if DEBUG
                // `-StudioDatabase db.collection` opens that collection, for screenshots.
                // `-StudioDatabase mongosh` opens the console.
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "mongosh" { selection = .mongoShell(connection: browser.name) }
                // `-StudioDatabase server` opens the Overview page.
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "server" { selection = .server(connection: browser.name) }
                // `-StudioDatabase users` opens Users & Roles.
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "users" { selection = .mongoUsers(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "oplog" { selection = .mongoOplog(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "sharding" { selection = .mongoSharding(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "replicaSet" { selection = .mongoReplicaSet(connection: browser.name) }
                if UserDefaults.standard.string(forKey: "StudioDatabase") == "profiler" { selection = .mongoProfiler(connection: browser.name) }
                if let wanted = UserDefaults.standard.string(forKey: "StudioDatabase"), let dot = wanted.firstIndex(of: ".") {
                    selection = .mongo(connection: browser.name, database: String(wanted[..<dot]), collection: String(wanted[wanted.index(after: dot)...]))
                    browser.expanded.insert(String(wanted[..<dot]))
                    await browser.loadCollections(of: String(wanted[..<dot]))
                }
                // `-StudioMongoManage newCollection:shop` (newDatabase, newView, rename, duplicate, dropCollection,
                // dropDatabase, databaseStats; `:database[.collection]`) opens that sheet.
                if let wanted = UserDefaults.standard.string(forKey: "StudioMongoManage") {
                    let parts = wanted.split(separator: ":", maxSplits: 1).map(String.init)
                    let place = parts.count > 1 ? parts[1].split(separator: ".", maxSplits: 1).map(String.init) : []
                    let database = place.first ?? "", collection = place.count > 1 ? place[1] : ""
                    if !database.isEmpty { await browser.loadCollections(of: database) }
                    browser.managing = switch parts[0] {
                    case "newCollection": .newCollection(database: database)
                    case "newView": .newView(database: database)
                    case "rename": .rename(database: database, collection: collection)
                    case "duplicate": .duplicate(database: database, collection: collection)
                    case "dropCollection": .dropCollection(database: database, collection: collection)
                    case "dropDatabase": .dropDatabase(database: database)
                    case "databaseStats": .databaseStats(database: database)
                    default: .newDatabase
                    }
                }
                #endif
            }
        }
    }

    func browser(_ name: String) -> MongoBrowser? {
        mongo.first { $0.name == name }
    }

    func target(_ item: DatabaseItem) -> DatabaseTarget {
        // A table opens its server's console with a query of it.
        let key: DatabaseItem = if case .table(let server, _) = item { .console(server: server) } else { item }
        if let target = targets[key] { return target }
        let target = DatabaseTarget()
        targets[key] = target
        return target
    }

    /// Reads what a server holds: its tables, or its databases.
    func load(_ server: DatabaseServer) {
        Task {
            do {
                switch server.kind {
                case .sql: tables[server.name] = try await server.tables()
                case .mongo:
                    let names = try await server.databases()
                    // The server's own databases last.
                    let system: Set = ["admin", "config", "local"]
                    databases[server.name] = names.filter { !system.contains($0) } + names.filter { system.contains($0) }
                }
                errors[server.name] = nil
            } catch {
                errors[server.name] = error.localizedDescription
            }
        }
    }

    func collections(of database: String, on server: String) -> [String]? {
        collections["\(server)/\(database)"]
    }

    func loadCollections(of database: String, on server: DatabaseServer) {
        guard collections["\(server.name)/\(database)"] == nil else { return }
        Task {
            do {
                collections["\(server.name)/\(database)"] = try await server.collections(in: database).sorted()
            } catch {
                errors[server.name] = error.localizedDescription
            }
        }
    }

    func forget() {
        tables = [:]
        databases = [:]
        collections = [:]
        errors = [:]
    }
}

/// The project's Databases page: its databases on the left — each MCP server that is one, with its tables or
/// its databases and collections — and the chosen one on the right.
/// The strip over a connection's page: the connection, then what of it is shown — so a page of numbers or rows
/// says whose they are without the panel.
struct DatabaseCrumb: View {
    let icon: String
    let connection: String
    let part: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text(verbatim: connection).fontWeight(.medium)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            Text(verbatim: part).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .studioGlassBar()
        .accessibilityElement(children: .combine)
    }
}

struct DatabasesPage: View {
    let model: ProjectDatabases
    let mcp: ProjectMCP
    /// Adds a server from the catalog to the project and saves it, as Edit Project → MCP servers does.
    let addServer: (MCPServerConfig) -> Void
    /// Takes the project's MCP server of that name out of it and saves it.
    let removeServer: (String) -> Void
    @State private var adding = false
    @State private var removing: String?

    /// What the page's + offers: the servers it shows — databases, storage, brokers and Vault — not the whole
    /// catalog; Figma, Jira and the rest are added in the project's settings and on Servers.
    static let offered = MCPCatalog.presets.filter { [.databases, .storage, .streaming].contains($0.category) || $0.id == "vault" }

    /// The connection's symbol, the one its header in the panel has.
    private func icon(of name: String) -> String {
        if model.browser(name) != nil { return "leaf" }
        if model.sqlBrowser(name) != nil { return "cylinder.split.1x2" }
        if model.redisBrowser(name) != nil { return "memorychip" }
        if model.storageBrowser(name) != nil { return "externaldrive" }
        if model.rabbitBrowser(name) != nil { return "tray.2" }
        if model.kafkaBrowser(name) != nil { return "wave.3.right" }
        if model.vaultBrowser(name) != nil { return "lock.shield" }
        return "cylinder"
    }

    /// What of the connection the page shows, named as its row in the panel is.
    private func part(_ item: DatabaseItem) -> String {
        switch item {
        case .console: String(localized: "Query")
        case .sqlConsole: String(localized: "Console")
        case .mongoShell: "mongosh"
        case .table(_, let name): name
        case .collection(_, let database, let name), .mongo(_, let database, let name): "\(database).\(name)"
        case .sqlTable(_, let schema, let table): "\(schema).\(table)"
        case .server: String(localized: "Overview")
        case .mongoUsers, .sqlUsers: String(localized: "Users & Roles")
        case .redisUsers: String(localized: "Users")
        case .mongoOplog: String(localized: "Oplog")
        case .mongoProfiler: String(localized: "Profiler")
        case .mongoSharding: String(localized: "Sharding")
        case .mongoReplicaSet: String(localized: "Replica Set")
        case .sqlReplication: String(localized: "Replication")
        case .redis(let name): model.redisBrowser(name)?.isSentinel == true ? String(localized: "Sentinel") : String(localized: "Keys")
        case .s3(_, let bucket): bucket
        case .rabbit(_, let part): part == .queues ? String(localized: "Queues") : String(localized: "Exchanges")
        case .kafka(_, let part): part == .topics ? String(localized: "Topics") : String(localized: "Consumer Groups")
        case .vault(_, let mount): mount.isEmpty ? String(localized: "Sign In…") : mount
        }
    }

    var body: some View {
        // A MongoDB the page reaches itself isn't listed again through its MCP server.
        let reached = model.reachedByHelpers
        let servers = DatabaseServer.all(in: mcp.tools).filter { !reached.contains($0.name) }
        Group {
        if servers.isEmpty, reached.isEmpty {
            empty
        } else {
            // The connections are the project's navigator, placed as the file tree is in Code.
            ProjectNavigatorSplit {
                VStack(spacing: 0) {
                // Whose page this is, over every page alike: the connection, then the part of it shown.
                if let item = model.selection {
                    let place = model.connections.first { $0.name == item.server }?.place
                    if let tag = ConnectionTag(name: item.server, place: place) {
                        ConnectionEnvironmentStrip(name: item.server, environment: tag, part: part(item))
                    } else {
                        DatabaseCrumb(icon: icon(of: item.server), connection: item.server, part: part(item))
                    }
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                }
                Group {
                    // A connection that didn't answer says so in the middle, as a cluster on the Kubernetes page does,
                    // rather than its page waiting.
                    if let name = model.selection?.server, let message = model.failure(of: name) {
                        ConnectionUnreachable(name: name, message: message) { Task { await model.reconnect(name) } }
                    } else if case .mongo(let name, let database, let collection)? = model.selection, let browser = model.browser(name) {
                        MongoCollectionPage(browser: browser, state: browser.state(of: database, collection))
                            .id(model.selection)
                    } else if case .mongoShell(let name)? = model.selection, let browser = model.browser(name) {
                        MongoQueryPage(browser: browser)
                    } else if case .mongoSharding(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoShardingPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .mongoReplicaSet(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoReplicaSetPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .mongoOplog(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoOplogPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .mongoProfiler(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoProfilerPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .mongoUsers(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoUsersPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .server(let name)? = model.selection, let browser = model.browser(name), let session = browser.session {
                        MongoOverviewPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .server(let name)? = model.selection, let browser = model.sqlBrowser(name), let session = browser.session {
                        SQLOverviewPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .server(let name)? = model.selection, let browser = model.redisBrowser(name), let session = browser.session {
                        RedisOverviewPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .sqlReplication(let name)? = model.selection, let browser = model.sqlBrowser(name), let session = browser.session {
                        SQLReplicationPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .sqlUsers(let name)? = model.selection, let browser = model.sqlBrowser(name), let session = browser.session {
                        SQLUsersPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .sqlTable(let name, let schema, let table)? = model.selection, let browser = model.sqlBrowser(name) {
                        SQLTablePage(browser: browser, state: browser.table(schema, table))
                            .id(model.selection)
                    } else if case .sqlConsole(let name)? = model.selection, let browser = model.sqlBrowser(name) {
                        SQLConsolePage(browser: browser, state: browser.console)
                            .id(model.selection)
                    } else if case .redisUsers(let name)? = model.selection, let browser = model.redisBrowser(name), let session = browser.session {
                        RedisUsersPage(browser: browser, session: session)
                            .id(model.selection)
                    } else if case .redis(let name)? = model.selection, let browser = model.redisBrowser(name) {
                        RedisPage(browser: browser)
                            .id(model.selection)
                    } else if case .s3(let name, let bucket)? = model.selection, let browser = model.storageBrowser(name) {
                        S3BucketPage(state: browser.bucket(bucket))
                            .id(model.selection)
                    } else if case .rabbit(let name, let part)? = model.selection, let browser = model.rabbitBrowser(name) {
                        RabbitPage(browser: browser, part: part)
                            .id(model.selection)
                    } else if case .vault(let name, let mount)? = model.selection, let browser = model.vaultBrowser(name) {
                        if let found = browser.mounts.first(where: { $0.path == mount || $0.name == mount }) {
                            VaultMountPage(state: browser.state(of: found))
                                .id(model.selection)
                        } else {
                            VaultSignInPage(browser: browser)
                        }
                    } else if case .kafka(let name, let part)? = model.selection, let browser = model.kafkaBrowser(name) {
                        KafkaPage(browser: browser, part: part)
                            .id(model.selection)
                    } else if let item = model.selection, let server = servers.first(where: { $0.name == item.server }) {
                        switch item {
                        case .console, .table:
                            SQLConsoleView(server: server, target: model.target(item))
                        case .collection(_, let database, let name):
                            CollectionView(server: server, database: database, collection: name, target: model.target(item))
                                .id(item)
                        case .mongo, .mongoShell, .server, .mongoUsers, .mongoOplog, .mongoProfiler, .mongoSharding, .mongoReplicaSet, .sqlConsole, .sqlTable, .sqlUsers, .sqlReplication, .vault, .redis, .redisUsers, .s3, .rabbit, .kafka:
                            connecting(item.server)
                        }
                    } else if let item = model.selection {
                        // Chosen, not connected yet: said, not an empty page (the user, 2026-12-13).
                        connecting(item.server)
                    } else if let name = reached.sorted().first(where: { model.failure(of: $0) != nil }), let message = model.failure(of: name) {
                        // Nothing chosen and a connection failed: why, in the middle, rather than an empty page.
                        ConnectionUnreachable(name: name, message: message) { Task { await model.reconnect(name) } }
                    } else {
                        chooseOne(servers)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                // The database programs AI Studio downloads, while they come.
                .overlay(alignment: .bottomTrailing) { DatabaseToolDownloadBanner() }
                .animation(.snappy, value: DatabaseToolDownloads.shared.running.count)
            } navigator: {
                VStack(spacing: 0) {
                    NavigatorPanel(title: "Connections (\(servers.count + reached.count))", symbol: "cylinder.split.1x2") {
                        sidebar(servers)
                    }
                    // Adding and removing at the list's foot, as on every page.
                    ListFoot(remove: removeChosen,
                             removeHelp: "Remove the chosen connection from the project") {
                        ListFootAdd.button("Add a Database…") { adding = true }
                    }
                }
            }
            // The Mongo jobs' sheet and messages hang on the page, so they show with the navigator hidden too.
            .sheet(item: Binding(get: { model.job }, set: { model.job = $0 })) { job in
                MongoJobSheet(session: job) { model.close(job) }
            }
            .sheet(item: Binding(get: { model.managing }, set: { model.managing = $0 })) { sheet in
                MongoManageSheet(browser: sheet.browser, what: sheet.what, open: { model.selection = $0 }, dropped: { database, collection in
                    if case .mongo(let name, let shown, let named)? = model.selection, name == sheet.browser.name, shown == database, collection == nil || named == collection {
                        model.selection = .server(connection: name)
                    }
                }) { model.managing = nil }
            }
            .alert(model.message ?? "", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
                Button("OK") {}
            }
            .task(id: servers.map(\.name)) {
                for server in servers { model.load(server) }
                let known = servers.map(\.name) + Array(model.reachedByHelpers)
                // Nothing opens by itself: only a choice whose server is gone is let go.
                if let server = model.selection?.server, !known.contains(server) { model.selection = nil }
            }
        }
        }
        // The project's MongoDBs, read again when its servers change.
        .task(id: [String(mcp.secretsRead)] + mcp.statuses.keys.sorted()) {
            model.sync(mcp.mongoConnections())
            model.sync(helpers: mcp.helperConnections())
            model.sync(storage: mcp.storageConnections())
            model.sync(brokers: mcp.queueConnections())
            model.sync(streams: mcp.streamConnections())
            model.sync(vaults: mcp.vaultConnections())
            #if DEBUG
            // `-StudioDisconnect name` disconnects that connection, for screenshots.
            if let name = UserDefaults.standard.string(forKey: "StudioDisconnect") { model.disconnect(name) }
            #endif
        }
        // Adding and removing are the same here as in the project's settings: the catalog's form, the server's name.
        .environment(\.removeConnection, ConnectionRemoval { removing = $0 })
        .environment(\.disconnectConnection, ConnectionRemoval { model.disconnect($0) })
        .sheet(isPresented: $adding) {
            MCPCatalogSheet(takenNames: Set(mcp.servers.map(\.name)), starting: .databases, presets: Self.offered) { server in
                adding = false
                if let server { addServer(server) }
            }
        }
        .confirmationDialog(Text("Remove \(removing ?? "") from the project?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove from Project", role: .destructive) {
                if let name = removing {
                    if model.selection?.server == name { model.selection = nil }
                    removeServer(name)
                }
                removing = nil
            }
        } message: {
            Text("Its MCP server leaves the project: agents lose its tools and the page its connection. The database itself is left as it is.")
        }
    }

    /// Removes the chosen connection after asking; nil while none is chosen.
    private var removeChosen: (() -> Void)? {
        guard let name = model.selection?.server else { return nil }
        return { removing = name }
    }

    private func chooseOne(_ servers: [DatabaseServer]) -> some View {
        ConnectionOverview(title: "Choose a database",
                           hint: "Select a connection below or choose a table, collection or key in the side panel.") {
            ForEach(NavigatorOrder.shared.sorted(model.connections, "db", name: \.name), id: \.name) { connection in
                let name = connection.name
                let disconnected = model.disconnected.contains(name)
                let destination = model.overview(of: name)
                ConnectionChoice(name: name, icon: icon(of: name), reconnect: disconnected) {
                    if disconnected {
                        Task { await model.connectAgain(name) }
                    } else {
                        model.selection = destination
                    }
                }
                .disabled(!disconnected && destination == nil)
            }
            ForEach(servers, id: \.name) { server in
                if server.kind == .sql {
                    ConnectionChoice(name: server.name, icon: "cylinder.split.1x2") {
                        model.selection = .console(server: server.name)
                    }
                } else {
                    DisclosureGroup {
                        ForEach(model.databases[server.name] ?? [], id: \.self) { database in
                            DisclosureGroup(database) {
                                if let collections = model.collections(of: database, on: server.name) {
                                    if collections.isEmpty { Text("No collections match.").foregroundStyle(.secondary) }
                                    ForEach(collections, id: \.self) { collection in
                                        ConnectionChoice(name: collection, icon: "doc.on.doc") {
                                            model.selection = .collection(server: server.name, database: database, name: collection)
                                        }
                                    }
                                } else {
                                    Text("Loading…").onAppear { model.loadCollections(of: database, on: server) }
                                }
                            }
                        }
                        if let error = model.errors[server.name] {
                            Text(verbatim: error).foregroundStyle(StudioColor.failure)
                        }
                    } label: {
                        Label { Text(verbatim: server.name) } icon: { Image(systemName: "leaf") }
                    }
                    .padding(12)
                }
            }
            Button("Add a Database…") { adding = true }.buttonStyle(.glassProminent).padding(.top, 10)
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "cylinder.split.1x2")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            if mcp.statuses.values.contains(where: { if case .connecting = $0 { true } else { false } }) {
                Text("Connecting the project's MCP servers…")
            } else {
                Text("No databases in this project")
                    .font(.headline)
                note("Add each database the project uses as an MCP server — MongoDB, Postgres, MySQL, SQL Server, ClickHouse, Redis, S3, RabbitMQ, Kafka. Agents work with them through it, and you see them here.")
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                Button("Add a Database…") { adding = true }
            }
            failures
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Database servers that didn't start: one of them may be the database the user is looking for. Others —
    /// Figma, a tracker — have their own places.
    @ViewBuilder private var failures: some View {
        let databases = Set(mcp.servers.filter(ProjectMCP.reachesDatabase).map(\.name))
        let failed = mcp.statuses.compactMap { name, status -> (String, String)? in
            if case .failed(let message) = status, databases.contains(name) { (name, message) } else { nil }
        }.sorted { $0.0 < $1.0 }
        ForEach(failed, id: \.0) { name, message in
            Label {
                Text(verbatim: "\(name): \(message)").lineLimit(2)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.failure)
            }
            .font(.caption)
            .help(Text(verbatim: message))
        }
    }

    private func sidebar(_ servers: [DatabaseServer]) -> some View {
        List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
            // Every connection in one list, in the order the user dragged them into; kinds mixed as they like.
            let connections = NavigatorOrder.shared.sorted(model.connections, "db", name: \.name)
            ForEach(connections, id: \.name) { connection in
                if model.disconnected.contains(connection.name) {
                    DisconnectedConnection(icon: connection.icon, name: connection.name) { Task { await model.connectAgain(connection.name) } }
                } else {
                    switch connection {
                    case .mongo(let browser): MongoSidebarSection(browser: browser) { model.selection = $0 }
                    case .sql(let browser): SQLSidebarSection(browser: browser) { model.selection = $0 }
                    case .redis(let browser): RedisSidebarSection(browser: browser)
                    case .storage(let browser): S3SidebarSection(browser: browser)
                    case .broker(let browser): RabbitSidebarSection(browser: browser)
                    case .stream(let browser): KafkaSidebarSection(browser: browser)
                    case .vault(let browser): VaultSidebarSection(browser: browser)
                    }
                }
            }
            .environment(\.navigatorReorder, NavigatorReorder(kind: "db", names: connections.map(\.name)))
            ForEach(servers, id: \.name) { server in
                Section {
                    switch server.kind {
                    case .sql:
                        Label("Query", systemImage: "terminal").tag(DatabaseItem.console(server: server.name))
                        ForEach(model.tables[server.name] ?? [], id: \.self) { table in
                            Label { Text(verbatim: table) } icon: { Image(systemName: "tablecells") }
                                .tag(DatabaseItem.table(server: server.name, name: table))
                        }
                    case .mongo:
                        ForEach(model.databases[server.name] ?? [], id: \.self) { database in
                            DisclosureGroup {
                                ForEach(model.collections(of: database, on: server.name) ?? [], id: \.self) { collection in
                                    Label { Text(verbatim: collection) } icon: { Image(systemName: "doc.on.doc") }
                                        .tag(DatabaseItem.collection(server: server.name, database: database, name: collection))
                                }
                            } label: {
                                Label { Text(verbatim: database) } icon: { Image(systemName: "cylinder") }
                            }
                            .onAppear { model.loadCollections(of: database, on: server) }
                        }
                    }
                    if let error = model.errors[server.name] {
                        Text(verbatim: error)
                            .font(.caption)
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(3)
                    }
                } header: {
                    HStack {
                        Image(systemName: server.kind == .mongo ? "leaf" : "cylinder.split.1x2")
                        Text(verbatim: server.name)
                        Spacer()
                        Button {
                            model.forget()
                            for server in servers { model.load(server) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Read again")
                        .accessibilityLabel("Read again")
                    }
                    .contextMenu { RemoveConnectionButton(name: server.name, disconnects: false) }
                }
            }
            failures
        }
        .onChange(of: model.selection) { _, item in
            // A table: its first rows in the console.
            if case .table(let server, let name) = item, let database = servers.first(where: { $0.name == server }) {
                let target = model.target(item!)
                target.query = "SELECT * FROM \(name) LIMIT 100"
                target.run { await database.query(target.query) }
            }
        }
    }

    /// A connection chosen while it connects.
    private func connecting(_ name: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Connecting to \(name)…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
