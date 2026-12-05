import AgentKit
import Foundation

/// Agents answering in Telegram: messages from the chats the user allowed go to an agent, a conversation per
/// chat, and its answer comes back. Changes are either declined or asked for with Allow and Deny buttons under a
/// message; other chats are told their id, to allow them in AI Studio, and get nothing else.
public actor TelegramGateway {
    public enum Status: Sendable, Equatable {
        case connecting
        case connected(bot: String)
        case failed(String)
    }

    /// Runs the agent on a chat's conversation, the new message last, with `gate` deciding its tool calls.
    public typealias Agent = @Sendable (_ messages: [ModelMessage], _ gate: any PermissionGate) async throws -> AsyncThrowingStream<AgentEvent, any Error>

    let bot: TelegramBot
    let allowed: Set<Int64>
    /// Whether a change is asked for in the chat; otherwise only reading is allowed.
    let asks: Bool
    let agent: Agent
    let onStatus: @Sendable (Status) -> Void
    /// A chat not allowed wrote: its id and who wrote, to offer allowing it.
    let onStranger: @Sendable (Int64, String) -> Void
    /// How long a change waits for Allow before it is declined.
    let approvalWait: Duration

    private var conversations: [Int64: [ModelMessage]] = [:]
    private var busy: Set<Int64> = []
    private struct Approval {
        let chat: Int64
        let message: Int
        let text: String
        let reply: CheckedContinuation<PermissionDecision, Never>
    }
    private var approvals: [String: Approval] = [:]

    public init(bot: TelegramBot, allowed: Set<Int64>, asks: Bool, approvalWait: Duration = .seconds(600),
                onStatus: @escaping @Sendable (Status) -> Void = { _ in },
                onStranger: @escaping @Sendable (Int64, String) -> Void = { _, _ in },
                agent: @escaping Agent) {
        self.bot = bot
        self.allowed = allowed
        self.asks = asks
        self.approvalWait = approvalWait
        self.onStatus = onStatus
        self.onStranger = onStranger
        self.agent = agent
    }

    /// Takes the bot's updates until cancelled; a refused token stops it, other failures are tried again.
    public func run() async {
        var offset: Int?
        var name: String?
        var failing = false
        while !Task.isCancelled {
            do {
                if name == nil {
                    onStatus(.connecting)
                    name = try await bot.name()
                    onStatus(.connected(bot: name!))
                }
                let updates = try await bot.updates(after: offset)
                for (id, update) in updates {
                    offset = id + 1
                    if let update { handle(update) }
                }
                if failing, let name {
                    failing = false
                    onStatus(.connected(bot: name))
                }
            } catch {
                if Task.isCancelled { break }
                failing = true
                let refused = (error as? TelegramError)?.code == 401
                onStatus(.failed(refused ? "Telegram doesn’t know this token." : error.localizedDescription))
                if refused { break }
                try? await Task.sleep(for: .seconds(15))
            }
        }
        for approval in approvals.values { approval.reply.resume(returning: .deny) }
        approvals = [:]
    }

    func handle(_ update: TelegramUpdate) {
        switch update {
        case .message(let chat, let from, let text):
            guard allowed.contains(chat) else {
                onStranger(chat, from)
                say("AI Studio doesn’t answer this chat yet. To allow it, add the chat’s id \(chat) in AI Studio → Settings → Telegram.", to: chat)
                return
            }
            let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if command == "/new" {
                conversations[chat] = nil
                say("A new conversation starts with the next message.", to: chat)
            } else if command == "/start" {
                say("Write to AI Studio’s agent here. /new starts a new conversation.", to: chat)
            } else if busy.contains(chat) {
                say("Still working on the previous message.", to: chat)
            } else {
                busy.insert(chat)
                Task { await answer(command, in: chat) }
            }
        case .button(let id, let chat, _, let data):
            let parts = data.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let approval = approvals[parts[1]], approval.chat == chat else {
                Task { try? await bot.answerButton(id, text: "This question is no longer open.") }
                return
            }
            settle(parts[1], parts[0] == "allow" ? .allow : .deny)
            Task { try? await bot.answerButton(id) }
        }
    }

    private func say(_ text: String, to chat: Int64) {
        Task { _ = try? await bot.send(text, to: chat) }
    }

    func answer(_ text: String, in chat: Int64) async {
        defer { busy.remove(chat) }
        let typing = Task {
            while !Task.isCancelled {
                try? await bot.typing(in: chat)
                try? await Task.sleep(for: .seconds(4))
            }
        }
        defer { typing.cancel() }
        let asks = asks
        let gate = RiskPolicy(autoAllow: .read) { [weak self] call, spec in
            guard asks, let self else { return .deny }
            return await self.approve(call, spec: spec, in: chat)
        }
        var reply = ""
        do {
            for try await event in try await agent((conversations[chat] ?? []) + [.user(text)], gate) {
                if case .finished(let all) = event {
                    conversations[chat] = all
                    reply = all.last(where: { $0.role == .assistant })?.text ?? ""
                }
            }
        } catch {
            reply = "⚠︎ " + error.localizedDescription
        }
        typing.cancel()
        for piece in TelegramBot.pieces(reply.isEmpty ? "(no answer)" : reply) {
            _ = try? await bot.send(piece, to: chat)
        }
    }

    /// Asks in the chat whether `call` may run, and waits for Allow or Deny.
    func approve(_ call: ToolCall, spec: ToolSpec, in chat: Int64) async -> PermissionDecision {
        let id = String(UUID().uuidString.prefix(8))
        let arguments = String(decoding: call.arguments.json(), as: UTF8.self)
        let text = "The agent asks to run \(call.name):\n" + (arguments.count > 1_500 ? arguments.prefix(1_500) + " …" : arguments)
        guard let message = try? await bot.send(text, to: chat, buttons: [[("Allow", "allow:" + id), ("Deny", "deny:" + id)]]) else {
            return .deny
        }
        let wait = approvalWait
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.settle(id, .deny)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { reply in
            approvals[id] = Approval(chat: chat, message: message, text: text, reply: reply)
        }
    }

    private func settle(_ id: String, _ decision: PermissionDecision) {
        guard let approval = approvals.removeValue(forKey: id) else { return }
        approval.reply.resume(returning: decision)
        let note = decision == .allow ? "✓ Allowed" : "✕ Denied"
        Task { try? await bot.edit(approval.message, in: approval.chat, text: approval.text + "\n\n" + note) }
    }
}
