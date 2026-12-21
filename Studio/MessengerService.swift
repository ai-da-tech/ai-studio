import AgentKit
import BuiltinTools
import Foundation
import Messengers
import Observation
import Providers
import Secrets
import Store

/// The bots the user connected, each answering through its own gateway while AI Studio runs. What it needs comes
/// from outside: where the connections are kept, the vault with their tokens, and the agent that answers.
@MainActor @Observable
final class MessengerService {
    static let shared = MessengerService(vault: KeychainVault(), agent: { messages, gate in try await MessengerService.defaultAgent(messages, gate: gate) })

    static let connectionsKey = "MessengerConnections"

    private(set) var connections: [MessengerConnection] = []
    weak var workspaces: TaskWorkspaces?
    private(set) var states: [MessengerConnection.ID: MessengerGateway.Status] = [:]
    /// Chats not allowed that wrote since AI Studio started, per connection, to allow from Settings.
    private(set) var strangers: [MessengerConnection.ID: [(id: String, name: String)]] = [:]
    private var running: [MessengerConnection.ID: Task<Void, Never>] = [:]
    private let vault: any SecretVault
    private let agent: MessengerGateway.Agent
    private let defaults: UserDefaults

    init(vault: any SecretVault, defaults: UserDefaults = .standard, agent: @escaping MessengerGateway.Agent) {
        self.vault = vault
        self.defaults = defaults
        self.agent = agent
        load()
    }

    private(set) var migrationError: String?

    private func load() {
        if let data = defaults.data(forKey: Self.connectionsKey), let saved = try? JSONDecoder().decode([MessengerConnection].self, from: data) {
            connections = saved
        }
        do { try moveOldTelegram() } catch { migrationError = error.localizedDescription }
    }

    /// The Telegram bot set before there were several connections becomes the first of them.
    private func moveOldTelegram() throws {
        let old = "telegram-bot-token"
        guard defaults.object(forKey: "TelegramEnabled") != nil else { return }
        var connection = MessengerConnection(kind: .telegram, name: "Telegram",
                                             chats: MessengerConnection.chats(from: defaults.string(forKey: "TelegramChats") ?? ""),
                                             asks: defaults.bool(forKey: "TelegramAsks"), isEnabled: defaults.bool(forKey: "TelegramEnabled"))
        if let token = try vault.read(old), !token.isEmpty {
            try vault.save(token, as: connection.tokenAccount)
        } else {
            connection.isEnabled = false
        }
        let data = try JSONEncoder().encode(connections + [connection])
        defaults.set(data, forKey: Self.connectionsKey)
        connections.append(connection)
        for key in ["TelegramEnabled", "TelegramChats", "TelegramAsks"] { defaults.removeObject(forKey: key) }
        try vault.delete(old)
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(connections), forKey: Self.connectionsKey)
    }

    func hasToken(_ connection: MessengerConnection) -> Bool {
        ((try? vault.read(connection.tokenAccount)) ?? nil)?.isEmpty == false
    }

    func setToken(_ token: String?, of connection: MessengerConnection) throws {
        if let token, !token.isEmpty { try vault.save(token, as: connection.tokenAccount) } else { try vault.delete(connection.tokenAccount) }
        restart(connection.id)
    }

    func add(_ kind: MessengerKind) -> MessengerConnection {
        let count = connections.filter { $0.kind == kind }.count
        let connection = MessengerConnection(kind: kind, name: count == 0 ? kind.title : "\(kind.title) \(count + 1)", isEnabled: false)
        connections.append(connection)
        save()
        return connection
    }

    func update(_ connection: MessengerConnection) {
        guard let index = connections.firstIndex(where: { $0.id == connection.id }) else { return }
        connections[index] = connection
        save()
        restart(connection.id)
    }

    func remove(_ connection: MessengerConnection) {
        stop(connection.id)
        try? vault.delete(connection.tokenAccount)
        connections.removeAll { $0.id == connection.id }
        strangers[connection.id] = nil
        save()
    }

    func allow(_ chat: String, in connection: MessengerConnection) {
        var changed = connection
        if !changed.chats.contains(chat) { changed.chats.append(chat) }
        strangers[connection.id]?.removeAll { $0.id == chat }
        update(changed)
    }

    func startAll() {
        for connection in connections { restart(connection.id) }
    }

    private func stop(_ id: MessengerConnection.ID) {
        running.removeValue(forKey: id)?.cancel()
        states[id] = nil
    }

    func restart(_ id: MessengerConnection.ID) {
        stop(id)
        guard let connection = connections.first(where: { $0.id == id }), connection.isEnabled,
              let token = (try? vault.read(connection.tokenAccount)) ?? nil, !token.isEmpty else { return }
        states[id] = .connecting
        let gateway = MessengerGateway(
            engine: connection.kind.engine(token: token), allowed: Set(connection.chats), asks: connection.asks,
            onStatus: { [weak self] status in Task { @MainActor in self?.show(status, for: id) } },
            onStranger: { [weak self] chat, name in Task { @MainActor in self?.met(chat, name, in: id) } },
            projectCommand: { [weak self] title in
                await self?.projectReply(connection, title: title) ?? "Unavailable"
            }, agent: agent)
        running[id] = Task { await gateway.run() }
    }

    private func projectReply(_ connection: MessengerConnection, title: String?) -> String {
        guard connections.contains(connection), connection.isEnabled, let id = connection.projectID,
              let workspaces, let store = workspaces.store,
              let project = workspaces.projects().first(where: { $0.id == id }) else { return "Project unavailable." }
        do {
            if let title {
                let assignee = workspaces.workspace(for: project).initialAgent().id
                let task = try store.add(ProjectTask(projectID: id, title: title, assignee: assignee))
                return project.name + " · " + task.id.uuidString.prefix(8) + " · " + task.title
            }
            let tasks = try store.tasks(in: id).lazy.filter { $0.status != .done }.prefix(10)
            return ([project.name] + tasks.map { $0.status.rawValue + " · " + $0.title.prefix(160) }).joined(separator: "\n")
        } catch { return "Task operation failed." }
    }

    private func show(_ status: MessengerGateway.Status, for id: MessengerConnection.ID) {
        if running[id] != nil { states[id] = status }
    }

    private func met(_ chat: String, _ name: String, in id: MessengerConnection.ID) {
        guard strangers[id]?.contains(where: { $0.id == chat }) != true else { return }
        strangers[id, default: []].append((chat, name))
    }

    /// The default agent, as Siri's: its provider and model, tools on this Mac, the gate the gateway gives.
    static func defaultAgent(_ messages: [ModelMessage], gate: any PermissionGate) async throws -> AsyncThrowingStream<AgentEvent, any Error> {
        let agent = AgentProfile.general
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        let key = try? provider.keychain.read()
        if provider.needsKey, (key ?? "").isEmpty {
            throw QuickAskFailure(String(localized: "Add an API key for \(provider.title) in AI Studio’s Settings."))
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        profile.systemPrompt += "\n\nYou are answering in a messenger, on the user's phone: keep it short, in plain text without Markdown tables or headings. "
            + "Anything that would change something either needs the user's approval in the chat or is declined."
        return AgentRuntime(backend: provider.backend(apiKey: key), tools: BuiltinTools.all(), gate: gate).run(profile, messages: messages)
    }
}
