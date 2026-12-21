import AgentKit
import Foundation

/// Agents answering in a messenger, whichever it is: the engine given hears and writes, the agent given answers.
/// Messages from the chats allowed go to the agent, a conversation per chat, and its answer comes back. Changes are
/// either declined or asked for with Allow and Deny under a message. Other chats are reported, and told their id
/// when they write directly to the bot — never in a group or server, where it would answer everyone.
public actor MessengerGateway {
    public enum Status: Sendable, Equatable {
        case connecting
        case connected(bot: String)
        case failed(String)
    }

    /// Runs the agent on a chat's conversation, the new message last, with `gate` deciding its tool calls.
    public typealias Agent = @Sendable (_ messages: [ModelMessage], _ gate: any PermissionGate) async throws -> AsyncThrowingStream<AgentEvent, any Error>

    let engine: any MessengerEngine
    let allowed: Set<String>
    let projectCommand: (@Sendable (String?) async -> String)?
    let asks: Bool
    let agent: Agent
    let onStatus: @Sendable (Status) -> Void
    /// A chat not allowed wrote: its id and who wrote, to offer allowing it.
    let onStranger: @Sendable (String, String) -> Void
    let approvalWait: Duration
    let retryWait: Duration

    private var conversations: [String: [ModelMessage]] = [:]
    private var busy: Set<String> = []
    private struct Approval {
        let chat: String
        let message: String
        let text: String
        let reply: CheckedContinuation<PermissionDecision, Never>
    }
    private var approvals: [String: Approval] = [:]

    public init(engine: any MessengerEngine, allowed: Set<String>, asks: Bool,
                approvalWait: Duration = .seconds(600), retryWait: Duration = .seconds(15),
                onStatus: @escaping @Sendable (Status) -> Void = { _ in },
                onStranger: @escaping @Sendable (String, String) -> Void = { _, _ in },
                projectCommand: (@Sendable (String?) async -> String)? = nil,
                agent: @escaping Agent) {
        self.projectCommand = projectCommand
        self.engine = engine
        self.allowed = allowed
        self.asks = asks
        self.approvalWait = approvalWait
        self.retryWait = retryWait
        self.onStatus = onStatus
        self.onStranger = onStranger
        self.agent = agent
    }

    /// Hears the bot until cancelled; connects again when the messenger asks or fails, but not with a token it refuses.
    public func run() async {
        var connected = false
        while !Task.isCancelled {
            do {
                if !connected {
                    onStatus(.connecting)
                    onStatus(.connected(bot: try await engine.connect()))
                    connected = true
                }
                for try await event in engine.events() { handle(event) }
            } catch {
                if Task.isCancelled { break }
                connected = false
                onStatus(.failed(error.localizedDescription))
                if (error as? MessengerError)?.refused == true { break }
                try? await Task.sleep(for: retryWait)
            }
        }
        for approval in approvals.values { approval.reply.resume(returning: .deny) }
        approvals = [:]
    }

    func handle(_ event: MessengerEvent) {
        switch event {
        case .message(let chat, let from, let text, let direct):
            guard allowed.contains(chat) else {
                onStranger(chat, from)
                if direct { say("AI Studio doesn’t answer this chat yet. To allow it, add the chat’s id \(chat) in AI Studio → Settings → Messengers.", to: chat) }
                return
            }
            let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if command == "/tasks" || command == "/task" || command.hasPrefix("/task ") {
                guard direct, let projectCommand, !busy.contains(chat) else { return }
                let title = command == "/tasks" ? nil : String(command.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                busy.insert(chat)
                Task {
                    defer { busy.remove(chat) }
                    if let title {
                        guard asks, !title.isEmpty, title.utf8.count <= 400 else {
                            say("Enable approvals and use /task followed by a short title.", to: chat)
                            return
                        }
                        let call = ToolCall(id: UUID().uuidString, name: "create_queued_task", arguments: .object(["title": .string(title)]))
                        guard case .allow = await approve(call, in: chat) else { return }
                    }
                    let reply = await projectCommand(title)
                    say(reply, to: chat)
                }
            } else if command == "/new" {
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
        case .button(let press, let chat, _, let data):
            let engine = engine
            Task { try? await engine.acknowledge(press) }
            let parts = data.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let approval = approvals[parts[1]], approval.chat == chat else { return }
            settle(parts[1], parts[0] == "allow" ? .allow : .deny)
        }
    }

    private func say(_ text: String, to chat: String) {
        let engine = engine
        Task { _ = try? await engine.send(text, to: chat) }
    }

    func answer(_ text: String, in chat: String) async {
        defer { busy.remove(chat) }
        let engine = engine
        let typing = Task {
            while !Task.isCancelled {
                try? await engine.typing(in: chat)
                try? await Task.sleep(for: .seconds(4))
            }
        }
        defer { typing.cancel() }
        let asks = asks
        let gate = RiskPolicy(autoAllow: .read) { [weak self] call, _ in
            guard asks, let self else { return .deny }
            return await self.approve(call, in: chat)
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
        for piece in engine.pieces(reply.isEmpty ? "(no answer)" : reply) {
            _ = try? await engine.send(piece, to: chat)
        }
    }

    /// Asks in the chat whether `call` may run, and waits for Allow or Deny.
    func approve(_ call: ToolCall, in chat: String) async -> PermissionDecision {
        let id = String(UUID().uuidString.prefix(8))
        let arguments = String(decoding: call.arguments.json(), as: UTF8.self)
        let text = "The agent asks to run \(call.name):\n" + (arguments.count > 1_200 ? arguments.prefix(1_200) + " …" : arguments)
        let buttons = [MessengerButton("Allow", data: "allow:" + id), MessengerButton("Deny", data: "deny:" + id, style: .danger)]
        guard let message = try? await engine.send(text, to: chat, buttons: buttons) else { return .deny }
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
        let engine = engine
        Task { try? await engine.edit(approval.message, in: approval.chat, text: approval.text + "\n\n" + note) }
    }
}
