import AgentKit
import AppKit
import Databases
import Foundation
import Kafka
import MCPKit
import Observation
import RabbitMQ
import S3
import Secrets
import Store
import Vault

/// A project's MCP servers while AI Studio runs: their status for the page and their tools for the agents.
/// Servers connect when the project is opened and again after its servers change.
@MainActor
@Observable
final class ProjectMCP {
    private(set) var statuses: [String: MCPHub.Status] = [:]
    /// Every connected server's tools, as agents get them.
    private(set) var tools: [any AgentKit.Tool] = []
    private(set) var revision = UUID()
    private var loading = false
    private var hub: MCPHub?
    private(set) var servers: [MCPServerConfig] {
        didSet { if servers != oldValue { readKinds() } }
    }
    /// What the servers reach, worked out when they change: the project page asks on every redraw whether to show
    /// Databases and Kubernetes, and parsing every server's settings each time slowed switching projects.
    private(set) var reachesDatabaseServers = false
    private(set) var kubeTargetList: [KubeTarget] = []

    private func readKinds() {
        reachesDatabaseServers = servers.contains(where: Self.reachesDatabase)
        kubeTargetList = Self.kubeTargets(of: servers)
    }
    private var workingDirectory: URL?
    private var connecting: Task<Void, Never>?
    /// Where the servers' secrets are; their configs hold references to them.
    private let vault: any SecretVault
    /// Servers with their secrets filled in, by name, for the config they were filled for. The Keychain is read
    /// off the main thread — it may wait on the user's permission — and the pages are told through
    /// `secretsRead` when the secrets are in.
    @ObservationIgnored private var resolvedServers: [String: (config: MCPServerConfig, resolved: MCPServerConfig?)] = [:]
    @ObservationIgnored private var filling: Task<Void, Never>?
    /// Counts the times the secrets were read, for pages that wait for them.
    private(set) var secretsRead = 0

    /// The server with its secrets, as last read; nil while they're being read, or when one is missing.
    private func resolved(_ server: MCPServerConfig) -> MCPServerConfig? {
        if let cached = resolvedServers[server.name], cached.config == server { return cached.resolved }
        fillSecrets()
        return nil
    }

    /// Reads the servers' secrets in the background, once at a time.
    private func fillSecrets() {
        guard filling == nil else { return }
        let servers = servers
        let vault = vault
        filling = Task { [weak self] in
            let filled = await Self.resolve(servers, from: vault)
            guard let self else { return }
            for (server, result) in zip(servers, filled) { resolvedServers[server.name] = (server, try? result.get()) }
            filling = nil
            secretsRead += 1
            // The servers changed while they were read: read the new ones too.
            if servers != self.servers { fillSecrets() }
        }
    }

    nonisolated private static func resolve(_ servers: [MCPServerConfig], from vault: any SecretVault) async -> [Result<MCPServerConfig, any Error>] {
        await Task.detached(priority: .userInitiated) {
            servers.map { server in Result { MCPCatalog.completingGitHub(MCPCatalog.completingAtlassian(try MCPSecrets.resolve(server, from: vault))) } }
        }.value
    }

    /// Whether any server reaches a database, storage, a broker or a stream, by its settings alone — no secrets
    /// read — for the project's tabs.
    func reachesDatabases() -> Bool { reachesDatabaseServers }

    /// Whether this server is a database's, storage's, a broker's or a stream's, by its settings alone.
    static func reachesDatabase(_ server: MCPServerConfig) -> Bool {
        guard case .stdio(_, let args, let env) = server.transport else { return false }
        return env["MDB_MCP_CONNECTION_STRING"] != nil || SQLConnection.from(environment: env) != nil || S3Connection.from(environment: env) != nil
            || env["RABBITMQ_MANAGEMENT_ENDPOINT"] != nil || env["RABBITMQ_AMQP_ENDPOINT"] != nil
            || env["BOOTSTRAP_SERVERS"] != nil || env["VAULT_ADDR"] != nil || (args.contains("--config") && args.contains { $0.contains("mcp-confluent") })
    }

    init(servers: [MCPServerConfig], workingDirectory: URL?, vault: any SecretVault) {
        self.servers = servers
        self.workingDirectory = workingDirectory
        self.vault = vault
        readKinds()
    }

    /// Connects the servers the first time the project is opened.
    func connectIfNeeded() {
        guard hub == nil, connecting == nil, !servers.isEmpty else { return }
        reconnect()
    }

    /// Connects if it hasn't and waits — at most `limit` — for the servers to be up: an agent's program started
    /// before them saw none of their tools (Codex without Figma, 2026-12-14), and it reads its list once.
    func ready(within limit: Duration = .seconds(20)) async {
        connectIfNeeded()
        // Waiting for a task's value in a task group also waits for it when the timeout wins.
        let deadline = ContinuousClock.now.advanced(by: limit)
        while loading, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Stops the servers and connects them again, as now configured.
    func reconnect() {
        revision = UUID()
        loading = true
        connecting?.cancel()
        let old = hub
        let servers = servers
        let vault = vault
        let workingDirectory = workingDirectory
        hub = nil
        tools = []
        statuses = Dictionary(uniqueKeysWithValues: servers.map { ($0.name, MCPHub.Status.connecting) })
        connecting = Task { [weak self] in
            // Secrets fill in only here, in memory, read off the main thread; a server whose secret is missing
            // shows why instead of starting.
            let filled = await Self.resolve(servers, from: vault)
            guard let self, !Task.isCancelled else { return }
            var ready: [MCPServerConfig] = []
            var missing: [String: MCPHub.Status] = [:]
            for (server, result) in zip(servers, filled) {
                switch result {
                case .success(let resolved):
                    resolvedServers[server.name] = (server, resolved)
                    // A server built into AI Studio runs this very executable, wherever the app now is.
                    ready.append(resolved.resolvingBuiltin(executable: Bundle.main.executablePath ?? ""))
                case .failure(let error):
                    resolvedServers[server.name] = (server, nil)
                    missing[server.name] = .failed(error.localizedDescription)
                }
            }
            secretsRead += 1
            // A remote server asking for OAuth sends the user to the browser once; the tokens stay in the Keychain.
            let oauth = MCPOAuth(vault: vault) { url in
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
            }
            let hub = MCPHub(servers: ready, workingDirectory: workingDirectory, oauth: oauth)
            self.hub = hub
            statuses = Dictionary(uniqueKeysWithValues: ready.map { ($0.name, MCPHub.Status.connecting) }).merging(missing) { $1 }
            // Statuses arrive from the hub's tasks; they land here only while this hub is still the current one.
            let report: @Sendable (String, MCPHub.Status) -> Void = { [weak self] name, status in
                Task { @MainActor in self?.apply(status, to: name, from: hub) }
            }
            await old?.stop()
            let arrived: @Sendable ([any AgentKit.Tool]) -> Void = { [weak self] tools in
                Task { @MainActor in self?.take(tools, from: hub) }
            }
            let tools = await hub.connect(report: report, arrived: arrived)
            guard !Task.isCancelled else { return }
            take(tools, from: hub)
            loading = false
            revision = UUID()
        }
    }

    private func apply(_ status: MCPHub.Status, to server: String, from hub: MCPHub) {
        guard self.hub === hub else { return }
        statuses[server] = status
    }

    private func take(_ tools: [any AgentKit.Tool], from hub: MCPHub) {
        guard self.hub === hub else { return }
        self.tools = tools
    }

    /// A MongoDB the project has as an MCP server: its name and connection string, read from the Keychain, for the
    /// Databases page's own helper — the same database agents reach through the server.
    struct MongoConnection: Hashable {
        let name: String
        let uri: String
        /// The server was set read-only; the page then changes nothing either.
        let readOnly: Bool
    }

    func mongoConnections() -> [MongoConnection] {
        servers.compactMap { server in
            guard case .stdio(_, _, let env) = server.transport, env["MDB_MCP_CONNECTION_STRING"] != nil,
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let uri = filled["MDB_MCP_CONNECTION_STRING"], !uri.isEmpty
            else { return nil }
            return MongoConnection(name: server.name, uri: uri, readOnly: (filled["MDB_MCP_READ_ONLY"] ?? "").lowercased() == "true")
        }
    }

    /// A SQL database or a Redis the page reaches with its own helper, where the MCP server's settings say how.
    struct HelperConnection: Hashable {
        let name: String
        let connection: SQLConnection
        /// The server was kept from writing; the page then asks nothing that writes.
        let readOnly: Bool
    }

    func helperConnections() -> [HelperConnection] {
        servers.compactMap { server in
            guard case .stdio(_, _, let env) = server.transport, SQLConnection.from(environment: env) != nil,
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let found = SQLConnection.from(environment: filled)
            else { return nil }
            return HelperConnection(name: server.name, connection: found.connection, readOnly: found.readOnly)
        }
    }

    /// An S3 MCP server of the project that has an access key: the page reaches its buckets with the same key.
    struct StorageConnection: Hashable {
        let name: String
        let connection: S3Connection
        let readOnly: Bool
    }

    func storageConnections() -> [StorageConnection] {
        servers.compactMap { server in
            guard case .stdio(_, _, let env) = server.transport, S3Connection.from(environment: env) != nil,
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let found = S3Connection.from(environment: filled)
            else { return nil }
            return StorageConnection(name: server.name, connection: found.connection, readOnly: found.readOnly)
        }
    }

    /// A Vault MCP server of the project: the page reaches the same Vault, signed in as the server is.
    struct VaultEntry: Hashable {
        let name: String
        let connection: VaultConnection
    }

    func vaultConnections() -> [VaultEntry] {
        servers.compactMap { server in
            guard case .stdio(_, _, let env) = server.transport, env["VAULT_ADDR"] != nil,
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let found = VaultConnection.from(environment: filled)
            else { return nil }
            return VaultEntry(name: server.name, connection: found)
        }
    }

    /// A RabbitMQ MCP server of the project: the page reaches the broker's management API with the same user.
    struct QueueConnection: Hashable {
        let name: String
        let connection: RabbitConnection
        let readOnly: Bool
    }

    func queueConnections() -> [QueueConnection] {
        servers.compactMap { server in
            // The endpoints carry the password, so they're keychain references until resolved.
            guard case .stdio(_, let args, let env) = server.transport,
                  env["RABBITMQ_MANAGEMENT_ENDPOINT"] != nil || env["RABBITMQ_AMQP_ENDPOINT"] != nil,
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let found = RabbitConnection.from(environment: filled, arguments: args)
            else { return nil }
            return QueueConnection(name: server.name, connection: found.connection, readOnly: found.readOnly)
        }
    }

    /// A Kafka MCP server of the project: the page reaches the cluster itself with the same brokers and key.
    struct StreamConnection: Hashable {
        let name: String
        let connection: KafkaConnection
        /// The server may produce; the page then may too.
        let allowsWrites: Bool
    }

    func streamConnections() -> [StreamConnection] {
        servers.compactMap { server in
            guard case .stdio(_, let args, let env) = server.transport,
                  env["BOOTSTRAP_SERVERS"] != nil || (args.contains("--config") && args.contains { $0.contains("mcp-confluent") }),
                  let resolved = resolved(server),
                  case .stdio(_, _, let filled) = resolved.transport, let found = KafkaConnection.from(environment: filled, arguments: args)
            else { return nil }
            return StreamConnection(name: server.name, connection: found, allowsWrites: filled["KAFKA_ALLOW_WRITES"]?.lowercased() == "true")
        }
    }

    /// A Kubernetes MCP server of the project: which kubeconfig, which of its contexts and namespaces.
    struct KubeTarget: Hashable {
        let name: String
        let kubeconfig: String?
        /// The contexts it allows; any but production ones when empty.
        let contexts: [String]
        let namespaces: [String]
        /// `READ_ONLY_MODE=false`: the server may scale, restart and delete pods, and so may the page.
        var allowsChanges = false
    }

    func kubeTargets() -> [KubeTarget] { kubeTargetList }

    static func kubeTargets(of servers: [MCPServerConfig]) -> [KubeTarget] {
        servers.compactMap { server in
            guard server.readsKubernetes, case .stdio(_, _, let env) = server.transport else { return nil }
            func list(_ name: String) -> [String] {
                (env[name] ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
            }
            let path = env["KUBECONFIG"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            return KubeTarget(name: server.name, kubeconfig: path, contexts: list("KUBE_CONTEXTS_ALLOWED"), namespaces: list("KUBE_NAMESPACES_FILTER"),
                              allowsChanges: env["READ_ONLY_MODE"]?.lowercased() == "false")
        }
    }

    /// Takes the project's servers as edited; running ones restart only when something changed.
    func update(servers: [MCPServerConfig], workingDirectory: URL?) {
        guard servers != self.servers || workingDirectory != self.workingDirectory else { return }
        self.servers = servers
        self.workingDirectory = workingDirectory
        guard hub != nil || connecting != nil else { return }
        if servers.isEmpty {
            stop()
        } else {
            reconnect()
        }
    }

    /// Stops the servers that run only for their calls — Xcode's bridge and its hammer in the menu bar — unless a
    /// call is under way: the project's agents are done for now.
    func releaseOnDemand() {
        guard let hub else { return }
        Task { await hub.releaseOnDemand() }
    }

    func stop() {
        revision = UUID()
        loading = false
        connecting?.cancel()
        connecting = nil
        let old = hub
        hub = nil
        tools = []
        statuses = [:]
        Task { await old?.stop() }
    }
}
