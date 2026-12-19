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

/// A MongoDB in the sidebar: its databases, each opening to its collections (a script runs from a database's menu); the whole of it
/// folds away under its header.
struct MongoSidebarSection: View {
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
        let expanded = Binding(get: { !browser.isCollapsed }, set: { browser.isCollapsed = !$0 })
        DisclosureGroup(isExpanded: expanded) {
            switch browser.state {
            case .connecting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
            case .failed:
                EmptyView()
            case .connected:
                Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                    .tag(DatabaseItem.server(connection: browser.name))
                    .help("The server's numbers, its cluster and what runs on it now")
                // The console has a row, as Overview has: found by looking, not only in a menu.
                Label { Text(verbatim: "mongosh") } icon: { Image(systemName: "terminal") }
                    .tag(DatabaseItem.mongoShell(connection: browser.name))
                    .help("Run a script with mongosh on this server")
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
        } label: {
            ConnectionHeader(icon: "leaf", name: browser.name, details: [mongoVersion, (try? MongoURI(browser.connection.uri))?.place],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(),
                             isExpanded: expanded, ownMenu: false) {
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
