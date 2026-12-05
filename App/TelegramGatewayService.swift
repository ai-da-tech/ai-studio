import AgentKit
import BuiltinTools
import Foundation
import Messengers
import Observation
import Providers
import Secrets

/// The Telegram gateway while AI Studio runs: started with the bot's token from the keychain, the chats allowed
/// and whether changes are asked for, all from Settings → Telegram; started again when they change.
@MainActor @Observable
final class TelegramGatewayService {
    static let shared = TelegramGatewayService()

    static let enabledKey = "TelegramEnabled"
    static let chatsKey = "TelegramChats"
    static let asksKey = "TelegramAsks"
    static let token = KeychainSecret(account: "telegram-bot-token")

    enum State: Equatable {
        case off
        case on(TelegramGateway.Status)
    }

    private(set) var state = State.off
    /// Chats not allowed that wrote since AI Studio started, to allow from Settings.
    private(set) var strangers: [(id: Int64, name: String)] = []
    private var running: Task<Void, Never>?

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            restart()
        }
    }

    var asks: Bool {
        get { UserDefaults.standard.bool(forKey: Self.asksKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.asksKey)
            restart()
        }
    }

    /// The chats allowed, as their ids separated by commas or spaces.
    var chats: String {
        get { UserDefaults.standard.string(forKey: Self.chatsKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.chatsKey) }
    }

    static func ids(_ text: String) -> Set<Int64> {
        Set(text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Int64($0) })
    }

    func allow(_ chat: Int64) {
        var ids = Self.ids(chats)
        ids.insert(chat)
        chats = ids.sorted().map(String.init).joined(separator: ", ")
        strangers.removeAll { $0.id == chat }
        restart()
    }

    func restart() {
        running?.cancel()
        running = nil
        guard isEnabled, let token = try? Self.token.read(), !token.isEmpty else {
            state = .off
            return
        }
        state = .on(.connecting)
        let gateway = TelegramGateway(
            bot: TelegramBot(token: token), allowed: Self.ids(chats), asks: asks,
            onStatus: { status in Task { @MainActor in TelegramGatewayService.shared.show(status) } },
            onStranger: { id, name in Task { @MainActor in TelegramGatewayService.shared.met(id, name) } },
            agent: { messages, gate in try await TelegramGatewayService.run(messages, gate: gate) })
        running = Task { await gateway.run() }
    }

    private func show(_ status: TelegramGateway.Status) {
        if running != nil { state = .on(status) }
    }

    private func met(_ id: Int64, _ name: String) {
        guard !strangers.contains(where: { $0.id == id }) else { return }
        strangers.append((id, name))
    }

    /// The default agent on a chat's conversation, as Siri's: its provider and model, tools on this Mac.
    static func run(_ messages: [ModelMessage], gate: any PermissionGate) async throws -> AsyncThrowingStream<AgentEvent, any Error> {
        let agent = AgentProfile.general
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        let key = try? provider.keychain.read()
        if provider.needsKey, (key ?? "").isEmpty {
            throw QuickAskFailure(String(localized: "Add an API key for \(provider.title) in AI Studio’s Settings."))
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        profile.systemPrompt += "\n\nYou are answering in Telegram, on the user's phone: keep it short, in plain text without Markdown tables or headings. "
            + (UserDefaults.standard.bool(forKey: asksKey)
                ? "Anything that would change something is asked for in the chat first, and may be denied."
                : "You may only read; anything that would change something is declined.")
        return AgentRuntime(backend: provider.backend(apiKey: key), tools: BuiltinTools.all(), gate: gate).run(profile, messages: messages)
    }
}
