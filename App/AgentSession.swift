import AgentKit
import BuiltinTools
import Foundation
import Observation
import Store

/// A project's conversation with its agents: runs the chosen agent, keeps every turn for display,
/// and holds the approval the agent is waiting for.
@MainActor
@Observable
final class AgentSession {
    /// A tool call waiting for the user.
    struct Approval: Identifiable {
        let id = UUID()
        let call: ToolCall
        let spec: ToolSpec
        fileprivate let reply: CheckedContinuation<PermissionDecision, Never>
    }

    enum Choice {
        case once
        /// Every later call of this tool by this agent runs without asking, until revoked in Settings.
        case forAgent
        case deny
    }

    /// One question and how the agent answered it.
    struct Turn: Identifiable {
        let id = UUID()
        let agentID: String
        let question: String
        var transcript = RunTranscript()
        var errorMessage: String?
    }

    /// The project's repositories on this Mac, where the agent works; empty for projects whose files aren't here.
    let folders: [URL]
    /// Who answers the next question.
    var agent: AgentProfile
    /// What the agent should know before its first question in this conversation, such as a task's history;
    /// added to its instructions.
    var briefing: () -> String? = { nil }
    /// Tools an agent gets besides the built-in ones, such as `@lead`'s task tools.
    var extraTools: (AgentProfile) -> [any Tool] = { _ in [] }
    /// Called when a turn ends — answered, failed or stopped — so it can be kept.
    var onTurnFinished: (Turn) -> Void = { _ in }
    private(set) var turns: [Turn] = []
    private(set) var isRunning = false
    private(set) var approval: Approval?
    /// The conversation so far as the model sees it, so a follow-up continues it.
    private var messages: [ModelMessage] = []
    private var task: Task<Void, Never>?

    init(agent: AgentProfile = .general, folders: [URL] = []) {
        self.agent = agent
        self.folders = folders
    }

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !question.isEmpty else { return }
        var turn = Turn(agentID: agent.id, question: question)
        let provider = ProviderSettings.provider
        let apiKey = try? provider.keychain.read()
        if provider.needsKey, (apiKey ?? "").isEmpty {
            turn.errorMessage = String(localized: "Add an API key for \(provider.title) in Settings.")
            turns.append(turn)
            return
        }
        var profile = agent
        profile.model = ProviderSettings.model(for: provider)
        if folders.count == 1, let folder = folders.first {
            profile.systemPrompt += "\n\nThe project is in \(folder.path(percentEncoded: false)). Work there unless asked otherwise."
        } else if !folders.isEmpty {
            let list = folders.map { "- \($0.lastPathComponent): \($0.path(percentEncoded: false))" }.joined(separator: "\n")
            profile.systemPrompt += "\n\nThe project spans these repositories; work in them unless asked otherwise:\n\(list)"
        }
        if messages.isEmpty, let briefing = briefing() {
            profile.systemPrompt += "\n\n" + briefing
        }
        let runtime = AgentRuntime(
            backend: provider.backend(apiKey: apiKey),
            tools: BuiltinTools.all() + extraTools(agent),
            gate: RiskPolicy { [weak self] call, spec in
                await self?.decide(call, spec: spec) ?? .deny
            }
        )
        let conversation = messages + [.user(question)]
        turns.append(turn)
        let index = turns.count - 1
        isRunning = true
        task = Task {
            do {
                for try await event in runtime.run(profile, messages: conversation) {
                    turns[index].transcript.apply(event)
                    if case .finished(let all) = event { messages = all }
                }
            } catch is CancellationError {
            } catch {
                turns[index].errorMessage = error.localizedDescription
            }
            isRunning = false
            onTurnFinished(turns[index])
        }
    }

    /// Forgets the conversation as the model sees it, so the next question starts over from the briefing —
    /// as when the task passes to another agent. What was shown stays.
    func startFresh() {
        stop()
        messages = []
    }

    /// Stops the agent's run; what it said so far stays.
    func stop() {
        task?.cancel()
        task = nil
        resolve(.deny)
        isRunning = false
    }

    func resolve(_ choice: Choice) {
        guard let approval else { return }
        self.approval = nil
        switch choice {
        case .once:
            approval.reply.resume(returning: .allow)
        case .forAgent:
            AgentGrants.allow(approval.spec.name, for: agent.id)
            approval.reply.resume(returning: .allow)
        case .deny:
            approval.reply.resume(returning: .deny)
        }
    }

    /// Stops the run and forgets the conversation.
    func reset() {
        stop()
        messages = []
        turns = []
    }

    private func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision {
        if !spec.alwaysAsks, AgentGrants.tools(for: agent.id).contains(spec.name) { return .allow }
        return await withCheckedContinuation { continuation in
            approval = Approval(call: call, spec: spec, reply: continuation)
        }
    }
}
