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

/// A project's MCP servers while AI Studio runs: their status for the page and their tools for the agents.
/// Servers connect when the project is opened and again after its servers change.
@MainActor
@Observable
final class ProjectMCP {
    private(set) var statuses: [String: MCPHub.Status] = [:]
    /// Every connected server's tools, as agents get them.
    private(set) var tools: [any AgentKit.Tool] = []
    private var hub: MCPHub?
    private var servers: [MCPServerConfig]
    private var workingDirectory: URL?
    private var connecting: Task<Void, Never>?
    /// Where the servers' secrets are; their configs hold references to them.
    private let vault: any SecretVault
    /// Servers with their secrets filled in, by name, for the config they were filled for. The pages ask for
    /// connections on every redraw of the toolbar; the Keychain is read once per server, not each time.
    @ObservationIgnored private var resolvedServers: [String: (config: MCPServerConfig, resolved: MCPServerConfig?)] = [:]

    /// The server with its secrets, read from the Keychain the first time; nil when one is missing.
    private func resolved(_ server: MCPServerConfig) -> MCPServerConfig? {
        if let cached = resolvedServers[server.name], cached.config == server { return cached.resolved }
        let resolved = try? MCPSecrets.resolve(server, from: vault)
        resolvedServers[server.name] = (server, resolved)
        return resolved
    }

    init(servers: [MCPServerConfig], workingDirectory: URL?, vault: any SecretVault) {
        self.servers = servers
        self.workingDirectory = workingDirectory
        self.vault = vault
    }

    /// Connects the servers the first time the project is opened.
    func connectIfNeeded() {
        guard hub == nil, !servers.isEmpty else { return }
        reconnect()
    }

    /// Stops the servers and connects them again, as now configured.
    func reconnect() {
        connecting?.cancel()
        let old = hub
        // Secrets fill in only here, in memory; a server whose secret is missing shows why instead of starting.
        var ready: [MCPServerConfig] = []
        var missing: [String: MCPHub.Status] = [:]
        for server in servers {
            do {
                // A server built into AI Studio runs this very executable, wherever the app now is.
                // Read again here, so a secret changed in the Keychain is taken; the pages' copy follows.
                let filled = try MCPSecrets.resolve(server, from: vault)
                resolvedServers[server.name] = (server, filled)
                ready.append(filled.resolvingBuiltin(executable: Bundle.main.executablePath ?? ""))
            } catch {
                missing[server.name] = .failed(error.localizedDescription)
            }
        }
        // A remote server asking for OAuth sends the user to the browser once; the tokens stay in the Keychain.
        let oauth = MCPOAuth(vault: vault) { url in
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        }
        let hub = MCPHub(servers: ready, workingDirectory: workingDirectory, oauth: oauth)
        self.hub = hub
        tools = []
        statuses = Dictionary(uniqueKeysWithValues: ready.map { ($0.name, MCPHub.Status.connecting) }).merging(missing) { $1 }
        // Statuses arrive from the hub's tasks; they land here only while this hub is still the current one.
        let report: @Sendable (String, MCPHub.Status) -> Void = { [weak self] name, status in
            Task { @MainActor in self?.apply(status, to: name, from: hub) }
        }
        connecting = Task { [weak self] in
            await old?.stop()
            let tools = await hub.connect(report: report)
            guard !Task.isCancelled else { return }
            self?.take(tools, from: hub)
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

    func kubeTargets() -> [KubeTarget] {
        servers.compactMap { server in
            guard case .stdio(let command, _, let env) = server.transport,
                  command.hasSuffix("k8s-mcp") || env.keys.contains(where: { $0.hasPrefix("KUBE_") })
            else { return nil }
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
        guard hub != nil else { return }
        if servers.isEmpty {
            stop()
        } else {
            reconnect()
        }
    }

    func stop() {
        connecting?.cancel()
        let old = hub
        hub = nil
        tools = []
        statuses = [:]
        Task { await old?.stop() }
    }
}
