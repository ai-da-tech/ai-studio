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

/// The project's databases, found among its MCP servers, with what has been read of them.
@MainActor
@Observable
final class ProjectDatabases {
    var selection: DatabaseItem?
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

    /// Names of the servers the page reaches itself; their MCP servers aren't listed again.
    var reachedByHelpers: Set<String> {
        Set(mongo.map(\.name) + sql.map(\.name) + redis.map(\.name) + storage.map(\.name) + brokers.map(\.name) + streams.map(\.name) + vaults.map(\.name))
    }

    /// Keeps a browser for each S3: new ones list their buckets, gone or changed ones are dropped.
    func sync(storage connections: [ProjectMCP.StorageConnection]) {
        let kept = storage.filter { connections.contains($0.entry) }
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
                if selection == nil, let bucket = browser.buckets.first { selection = .s3(connection: browser.name, bucket: bucket.name) }
            }
        }
    }

    func storageBrowser(_ name: String) -> S3Browser? { storage.first { $0.name == name } }

    /// Keeps a browser for each Vault: new ones sign in with the token they have and list their mounts.
    func sync(vaults connections: [ProjectMCP.VaultEntry]) {
        let kept = vaults.filter { connections.contains($0.entry) }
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
                if selection == nil {
                    selection = .vault(connection: browser.name, mount: browser.mounts.first?.path ?? "")
                } else if case .vault(browser.name, "")? = selection, let mount = browser.mounts.first {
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
                if selection == nil, case .connected = browser.state { selection = .rabbit(connection: browser.name, part: .queues) }
            }
        }
    }

    func rabbitBrowser(_ name: String) -> RabbitBrowser? { brokers.first { $0.name == name } }

    /// Keeps a browser for each Kafka cluster, as for RabbitMQ.
    func sync(streams connections: [ProjectMCP.StreamConnection]) {
        let kept = streams.filter { connections.contains($0.entry) }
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
                if selection == nil, case .connected = browser.state { selection = .kafka(connection: browser.name, part: .topics) }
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
        sql = databases.map { entry in keptSQL.first { $0.entry == entry } ?? SQLBrowser(entry) }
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
                if selection == nil, browser.session != nil { selection = .sqlConsole(connection: browser.name) }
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
                if selection == nil, browser.session != nil { selection = .redis(connection: browser.name) }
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
        if selection == nil { selection = firstPlace(of: name) }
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
                // Nothing chosen yet: the server's Overview; its databases stay closed until opened.
                if selection == nil, browser.session != nil { selection = .server(connection: browser.name) }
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
                    // Nothing chosen yet: the first collection of the first database of the user's.
                    if selection == nil, let first = names.first(where: { !system.contains($0) }) {
                        let found = try await server.collections(in: first).sorted()
                        collections["\(server.name)/\(first)"] = found
                        if selection == nil, let collection = found.first {
                            selection = .collection(server: server.name, database: first, name: collection)
                        }
                    }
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
                            EmptyView()
                        }
                    } else {
                        note("Choose a database in the panel.")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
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
                if model.selection == nil || !known.contains(model.selection?.server ?? "") {
                    model.selection = servers.first.map { $0.kind == .sql ? .console(server: $0.name) : nil } ?? nil
                }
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
            ForEach(model.mongo, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "leaf", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    MongoSidebarSection(browser: browser) { model.selection = $0 }
                }
            }
            ForEach(model.sql, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "cylinder.split.1x2", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    SQLSidebarSection(browser: browser) { model.selection = $0 }
                }
            }
            ForEach(model.redis, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "memorychip", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    RedisSidebarSection(browser: browser)
                }
            }
            ForEach(model.storage, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "externaldrive", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    S3SidebarSection(browser: browser)
                }
            }
            ForEach(model.brokers, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "tray.2", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    RabbitSidebarSection(browser: browser)
                }
            }
            ForEach(model.streams, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "wave.3.right", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    KafkaSidebarSection(browser: browser)
                }
            }
            ForEach(model.vaults, id: \.name) { browser in
                if model.disconnected.contains(browser.name) {
                    DisconnectedConnection(icon: "lock.shield", name: browser.name) { Task { await model.connectAgain(browser.name) } }
                } else {
                    VaultSidebarSection(browser: browser)
                }
            }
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
}

// MARK: SQL

private struct SQLConsoleView: View {
    let server: DatabaseServer
    @Bindable var target: DatabaseTarget
    @State private var asksToRun = false

    var body: some View {
        // Not VSplitView: it can take more width than the page has and show its left part off the edge.
        RememberedSplit(storageKey: "SQLQueryOutcomeShare", minLeading: 80, minTrailing: 120, defaultFraction: 0.7, vertical: true) {
            HStack(alignment: .top, spacing: 0) {
                MongoPipelineEditor(text: $target.query, kind: nil, sql: true)
                    .padding(6)
                    .accessibilityLabel("Query")
                VStack(alignment: .trailing, spacing: 6) {
                    if target.isRunning {
                        Button("Stop") { target.cancel() }
                    } else {
                        Button {
                            if SQLStatement.onlyReads(target.query) { run() } else { asksToRun = true }
                        } label: {
                            Label("Run", systemImage: "play.fill")
                        }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(target.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Run the query (⌘↩)")
                    }
                }
                .padding(8)
            }
        } trailing: {
            OutcomeView(target: target, empty: "Write a query and press ⌘↩.")
        }
        .confirmationDialog("Run a statement that may change the database?", isPresented: $asksToRun) {
            Button("Run on “\(server.name)”", role: .destructive, action: run)
        } message: {
            Text("It doesn't start with SELECT, so it may write. It runs as the server's user, with no undo.")
        }
    }

    private func run() {
        let sql = target.query.trimmingCharacters(in: .whitespacesAndNewlines)
        target.run { await server.query(sql) }
    }
}

// MARK: MongoDB

private struct CollectionView: View {
    let server: DatabaseServer
    let database: String
    let collection: String
    @Bindable var target: DatabaseTarget
    @State private var asksToRun = false

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            OutcomeView(target: target, empty: "Press Find to see the documents.")
        }
        .task {
            if target.outcome == nil { find() }
        }
        .confirmationDialog("Run a pipeline that writes?", isPresented: $asksToRun) {
            Button("Run on “\(database).\(collection)”", role: .destructive, action: aggregate)
        } message: {
            Text("It has $out or $merge, which write its result into a collection.")
        }
    }

    private var bar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(verbatim: "\(database).\(collection)")
                    .font(.headline)
                if let count = target.count {
                    Text("\(count) documents").foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Query", selection: $target.aggregating) {
                    Text("Find").tag(false)
                    Text("Aggregate").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if target.aggregating {
                HStack(alignment: .top) {
                    TextEditor(text: $target.pipeline)
                        .font(.code())
                        .frame(height: 90)
                        .scrollContentBackground(.hidden)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel("Pipeline")
                    runButton
                }
            } else {
                HStack(spacing: 8) {
                    field("Filter", text: $target.filter, prompt: "{ status: 'new' }")
                        .frame(minWidth: 200)
                    field("Sort", text: $target.sort, prompt: "{ _id: -1 }")
                        .frame(maxWidth: 160)
                    field("Fields", text: $target.projection, prompt: "{ name: 1 }")
                        .frame(maxWidth: 160)
                    Picker("Limit", selection: $target.limit) {
                        ForEach([20, 50, 100, 500, 1000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                    }
                    .fixedSize()
                    .help("At most this many documents")
                    runButton
                }
            }
        }
        .controlSize(.small)
        .padding(10)
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt))
            .font(.code())
            .textFieldStyle(.roundedBorder)
            .onSubmit(find)
            .help(title)
    }

    @ViewBuilder private var runButton: some View {
        if target.isRunning {
            Button("Stop") { target.cancel() }
        } else if target.aggregating {
            Button("Run", systemImage: "play.fill") {
                if target.pipeline.contains("$out") || target.pipeline.contains("$merge") { asksToRun = true } else { aggregate() }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .help("Run the pipeline (⌘↩)")
        } else {
            Button("Find", systemImage: "magnifyingglass", action: find)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Find the documents (↩)")
        }
    }

    private func find() {
        let (server, database, collection) = (server, database, collection)
        let (filter, sort, projection, limit) = (target.filter, target.sort, target.projection, target.limit)
        let target = target
        target.run { await server.find(database: database, collection: collection, filter: filter, sort: sort, projection: projection, limit: limit) }
        Task { target.setCount(try? await server.count(database: database, collection: collection, filter: filter)) }
    }

    private func aggregate() {
        let (server, database, collection, pipeline) = (server, database, collection, target.pipeline)
        target.run { await server.aggregate(database: database, collection: collection, pipeline: pipeline) }
    }
}

// MARK: Results

/// A query's outcome: rows or documents as a table — a document's whole JSON beside it when one is picked — or
/// what the database said.
private struct OutcomeView: View {
    let target: DatabaseTarget
    let empty: LocalizedStringKey
    @State private var picked: Int?

    var body: some View {
        if target.isRunning {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch target.outcome {
            case nil:
                note(empty).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .done:
                Text("Done, no rows came back\(tookText).")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                said(message, color: StudioColor.failure)
            case .text(let text):
                said(text, color: .primary)
            case .rows(let table):
                withFooter(table, count: table.rows.count) {
                    QueryTableView(table: table, picked: .constant(nil))
                }
            case .documents(let raw):
                let documents = raw.map(MongoDocument.init)
                let table = QueryTable(columns: MongoDocument.columns(of: documents), rows: documents.map { document in
                    let fields = Dictionary(document.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
                    return MongoDocument.columns(of: documents).map { fields[$0] ?? nil }
                })
                withFooter(table, count: documents.count) {
                    // A plain stack, not HSplitView: AppKit's split view laid the grid out as wide as its rows.
                    HStack(spacing: 0) {
                        QueryTableView(table: table, picked: $picked)
                        if let picked, documents.indices.contains(picked) {
                            Rectangle().fill(StudioColor.hairline).frame(width: 1)
                            ScrollView {
                                MongoCodeText(text: documents[picked].pretty, delta: -1)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                            }
                            .frame(width: 340)
                        }
                    }
                    .onChange(of: raw) { picked = nil }
                }
            }
        }
    }

    private func said(_ text: String, color: Color) -> some View {
        ScrollView {
            Text(verbatim: text)
                .font(.code(-1))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
    }

    private func withFooter(_ table: QueryTable, count: Int, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            content()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Text("\(count) rows\(tookText)")
                Spacer()
                Button("Copy as TSV") { copy(table) }
                    .buttonStyle(.borderless)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
    }

    private var tookText: String {
        guard let took = target.took else { return "" }
        return " · " + took.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow, maximumUnitCount: 1))
    }

    private func copy(_ table: QueryTable) {
        let clean = { (cell: String?) in (cell ?? "").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        let lines = [table.columns.joined(separator: "\t")] + table.rows.map { $0.map(clean).joined(separator: "\t") }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

/// Rows in a grid that scrolls both ways; columns as wide as their content, up to a limit. A click picks a row.
struct QueryTableView: View {
    let table: QueryTable
    @Binding var picked: Int?
    /// More rows than this are not drawn; the count below says how many came.
    private let shownRows = 2_000

    var body: some View {
        let widths = columnWidths
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                Section {
                    ForEach(Array(table.rows.prefix(shownRows).enumerated()), id: \.offset) { index, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                                Group {
                                    if let cell {
                                        Text(verbatim: cell)
                                    } else {
                                        Text(verbatim: "NULL").foregroundStyle(.tertiary)
                                    }
                                }
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                            }
                        }
                        .frame(height: 20)
                        .background(background(index))
                        .contentShape(Rectangle())
                        .onTapGesture { picked = picked == index ? nil : index }
                    }
                } header: {
                    HStack(spacing: 0) {
                        ForEach(Array(table.columns.enumerated()), id: \.offset) { column, name in
                            Text(verbatim: name)
                                .bold()
                                .lineLimit(1)
                                .frame(width: widths[column], alignment: .leading)
                                .padding(.horizontal, 6)
                        }
                    }
                    .frame(height: 22)
                    .background(.bar)
                }
            }
            .font(.code(-1))
            // As wide as its rows: a lazy stack takes the visible width, and rows wider than that were centred in it,
            // the first columns out of reach to the left.
            .frame(width: widths.reduce(0, +) + CGFloat(widths.count) * 12, alignment: .leading)
        }
        // Asks for no more than a pane's width: a scroll view's ideal is its content's, and a split view gave the grid all
        // of it — the page then grew wider than the window and showed centred with its first columns cut off.
        .frame(minWidth: 120, idealWidth: 300, maxWidth: .infinity)
    }

    private func background(_ index: Int) -> AnyShapeStyle {
        if picked == index { return AnyShapeStyle(StudioColor.accent.opacity(0.25)) }
        return index.isMultiple(of: 2) ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary.opacity(0.3))
    }

    /// The longest of the first rows (the bold header too) in the code font the grid is drawn in, between 40 and 320 —
    /// the editor's size changes it, so a fixed width a character cut values short at a bigger size.
    private var columnWidths: [CGFloat] {
        let font = CodeFont.ns(-1), bold = CodeFont.ns(-1, weight: .bold)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        return table.columns.indices.map { column in
            let longest = table.rows.prefix(200).map { ($0[column] ?? "NULL").count }.max() ?? 0
            let header = (table.columns[column] as NSString).size(withAttributes: [.font: bold]).width
            return min(320, max(40, ceil(max(CGFloat(longest) * advance, header)) + 2))
        }
    }
}

/// A MongoDB in the sidebar: its databases, each opening to its collections (a script runs from a database's menu); the whole of it
/// folds away under its header.
private struct MongoSidebarSection: View {
    let browser: MongoBrowser
    let select: (DatabaseItem) -> Void

    /// "MongoDB 7.0.4", with the replica set or the kind of cluster when it isn't one server.
    private var mongoVersion: String {
        guard case .connected(let server) = browser.state else { return "MongoDB" }
        let version = ["MongoDB", server.version].compactMap { $0 }.joined(separator: " ")
        let topology = server.setName ?? (server.topology == "standalone" ? nil : server.topology)
        return [version, topology].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Section {
            if !browser.isCollapsed {
                switch browser.state {
                case .connecting:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Connecting…").foregroundStyle(.secondary)
                    }
                case .failed:
                    EmptyView()
                case .connected:
                    // No Query row and no filter, to keep the list short: a script runs from a database's menu (Run Script).
                    Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                        .tag(DatabaseItem.server(connection: browser.name))
                        .help("The server's numbers, its cluster and what runs on it now")
                    Label("Users & Roles", systemImage: "person.2")
                        .tag(DatabaseItem.mongoUsers(connection: browser.name))
                        .help("Who signs in to the server, and what each may do")
                    if case .connected(let server) = browser.state, server.topology == "sharded" {
                        Label("Sharding", systemImage: "square.stack.3d.up")
                            .tag(DatabaseItem.mongoSharding(connection: browser.name))
                            .help("The balancer, the sharded collections, the shards and each database's primary")
                    }
                    if case .connected(let server) = browser.state, server.topology == "replicaSet" {
                        Label("Replica Set", systemImage: "server.rack")
                            .tag(DatabaseItem.mongoReplicaSet(connection: browser.name))
                            .help("The members, elections and the set's configuration")
                        Label("Oplog", systemImage: "clock.arrow.2.circlepath")
                            .tag(DatabaseItem.mongoOplog(connection: browser.name))
                            .help("The replica set's journal of changes, newest first")
                    }
                    // A mongos keeps no profile: each shard's members do, so the row would only say so.
                    if case .connected(let server) = browser.state, server.topology != "sharded" {
                        Label("Profiler", systemImage: "gauge.with.needle")
                            .tag(DatabaseItem.mongoProfiler(connection: browser.name))
                            .help("Slow queries: the operations a database's profiler records, with how long each took and whether it read a whole collection")
                    }
                    ForEach(browser.shownDatabases, id: \.name) { database in
                        databaseRow(database)
                    }
                }
            }
        } header: {
            ConnectionHeader(icon: "leaf", name: browser.name, details: [mongoVersion, (try? MongoURI(browser.connection.uri))?.place],
                             problem: { if case .failed(let message) = browser.state { message } else { nil } }(),
                             isExpanded: Binding(get: { !browser.isCollapsed }, set: { browser.isCollapsed = !$0 }), ownMenu: false) {
                Task { await browser.reload() }
            }
            // ⌥⌘← folds the connection and its databases; ⌥⌘→ opens the connection.
            .onTreeAll { open in
                withAnimation(.snappy) { browser.isCollapsed = !open }
                if !open { browser.expanded = [] }
            }
            .contextMenu {
                Button("Run Script") { browser.openQuery(database: nil); select(.mongoShell(connection: browser.name)) }
                Button("Create Database…") { browser.managing = .newDatabase }
                    .disabled(browser.connection.readOnly || browser.session == nil)
                Button("Restore a Dump…") { browser.restoreDump() }
                    .disabled(browser.connection.readOnly)
                Button("Collapse All Databases") { browser.expanded = [] }
                    .disabled(browser.expanded.isEmpty)
                Button(browser.isCollapsed ? "Show" : "Hide") { browser.isCollapsed.toggle() }
                RemoveConnectionButton(name: browser.name)
            }
        }
    }

    private func databaseRow(_ database: MongoSession.Database) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { browser.expanded.contains(database.name) },
            set: { open in
                if open {
                    browser.expanded.insert(database.name)
                    // A database's collections are read as it opens, not all of them at the start.
                    Task { await browser.loadCollections(of: database.name) }
                } else {
                    browser.expanded.remove(database.name)
                }
            }
        )) {
            ForEach(browser.shownCollections(of: database.name), id: \.name) { collection in
                Label {
                    Text(verbatim: collection.name)
                } icon: {
                    Image(systemName: collection.type == "view" ? "eye" : "doc.text").foregroundStyle(.secondary)
                }
                .tag(DatabaseItem.mongo(connection: browser.name, database: database.name, collection: collection.name))
                .contextMenu {
                    let readOnly = browser.connection.readOnly
                    let system = collection.name.hasPrefix("system.")
                    Button("Run Script in \(database.name)") { shell(in: database.name) }
                    Button("Collection Stats") {
                        browser.state(of: database.name, collection.name).section = .stats
                        select(.mongo(connection: browser.name, database: database.name, collection: collection.name))
                    }
                    Divider()
                    Button("Dump Collection…") { browser.dump(database.name, collection: collection.name) }
                    Button("Import Documents…") { browser.importDocuments(into: database.name, collection.name) }
                        .disabled(readOnly)
                    Divider()
                    Button("Rename…") { browser.managing = .rename(database: database.name, collection: collection.name) }
                        .disabled(readOnly || system)
                    Button("Duplicate…") { browser.managing = .duplicate(database: database.name, collection: collection.name) }
                        .disabled(readOnly || system || collection.type == "timeseries")
                    Button("Drop Collection…", role: .destructive) { browser.managing = .dropCollection(database: database.name, collection: collection.name) }
                        .disabled(readOnly || system)
                    Divider()
                    Button("Copy Namespace") { copy("\(database.name).\(collection.name)") }
                }
            }
        } label: {
            Label {
                // The size right after the name, as a tree shows it, not off at the far edge.
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(verbatim: database.name).lineLimit(1)
                    if let size = database.sizeOnDisk {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            } icon: {
                Image(systemName: "cylinder").foregroundStyle(.secondary)
            }
            .contextMenu {
                let readOnly = browser.connection.readOnly
                let system = MongoBrowser.systemDatabases.contains(database.name)
                Button("Run Script in \(database.name)") { shell(in: database.name) }
                Button("Database Stats") { browser.managing = .databaseStats(database: database.name) }
                Divider()
                Button("Create Collection…") { browser.managing = .newCollection(database: database.name) }
                    .disabled(readOnly || system)
                Button("Create View…") { browser.managing = .newView(database: database.name) }
                    .disabled(readOnly || system)
                Divider()
                Button("Dump Database…") { browser.dump(database.name) }
                Button("Restore into \(database.name)…") { browser.restore(into: database.name) }
                    .disabled(readOnly)
                Divider()
                Button("Drop Database…", role: .destructive) { browser.managing = .dropDatabase(database: database.name) }
                    .disabled(readOnly || system)
                Button("Copy Name") { copy(database.name) }
            }
        }
    }

    private func shell(in database: String) {
        browser.openQuery(database: database)
        select(.mongoShell(connection: browser.name))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A MongoDB's Overview page: the server's numbers and charts, its cluster and what runs on it.
struct MongoOverviewPage: View {
    let browser: MongoBrowser
    let session: MongoSession

    var body: some View {
        let session = session
        let browser = browser
        let read: @MainActor () async throws -> DatabaseOverview = { try await session.overview() }
        let kill: @MainActor (String) async throws -> Void = { try await session.killOperation($0) }
        let restore: (@MainActor () -> Void)? = browser.connection.readOnly ? nil : { @MainActor in browser.restoreDump() }
        return DatabaseOverviewPage(state: browser.server, readOnly: browser.connection.readOnly, read: read, kill: kill, restore: restore)
    }
}

/// A SQL database's Overview page: connections, load, memory, replication or cluster, and the statements running now.
struct SQLOverviewPage: View {
    let browser: SQLBrowser
    let session: SQLSession

    var body: some View {
        let session = session
        let read: @MainActor () async throws -> DatabaseOverview = { try await session.overview() }
        let kill: @MainActor (String) async throws -> Void = { try await session.cancelOperation($0) }
        let browser = browser
        let restore: (@MainActor () -> Void)? = browser.entry.readOnly ? nil : { @MainActor in browser.restoreDump() }
        return DatabaseOverviewPage(state: browser.server, readOnly: browser.entry.readOnly, read: read, kill: kill, restore: restore)
    }
}

/// A Redis's Overview page: memory, clients, replication or cluster, and the slow log.
struct RedisOverviewPage: View {
    let browser: RedisBrowser
    let session: RedisSession

    var body: some View {
        let session = session
        let read: @MainActor () async throws -> DatabaseOverview = { try await session.overview() }
        let kill: @MainActor (String) async throws -> Void = { try await session.killClient($0) }
        return DatabaseOverviewPage(state: browser.server, readOnly: browser.entry.readOnly, read: read, kill: kill, restore: nil)
    }
}
