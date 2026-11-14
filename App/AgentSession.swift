import AgentKit
import BuiltinTools
import Foundation
import Observation

/// One conversation in the ask panel: runs the agent, keeps what it did for display, and holds
/// the approval the agent is waiting for.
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

    let agent: AgentProfile
    private(set) var transcript = RunTranscript()
    private(set) var isRunning = false
    private(set) var errorMessage: String?
    private(set) var approval: Approval?
    /// The conversation so far, so a follow-up question continues it.
    private var messages: [ModelMessage] = []
    private var task: Task<Void, Never>?

    init(agent: AgentProfile = .general) {
        self.agent = agent
    }

    /// Whether the panel has anything to show below the question.
    var hasActivity: Bool {
        isRunning || transcript.isFinished || errorMessage != nil
    }

    func ask(_ question: String) {
        guard !isRunning, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let provider = ProviderSettings.provider
        let apiKey = try? provider.keychain.read()
        if provider.needsKey, (apiKey ?? "").isEmpty {
            transcript = RunTranscript()
            errorMessage = String(localized: "Add an API key for \(provider.title) in Settings.")
            return
        }
        var profile = agent
        profile.model = ProviderSettings.model(for: provider)
        let runtime = AgentRuntime(
            backend: provider.backend(apiKey: apiKey),
            tools: BuiltinTools.all(),
            gate: RiskPolicy { [weak self] call, spec in
                await self?.decide(call, spec: spec) ?? .deny
            }
        )
        let conversation = messages + [.user(question)]
        transcript = RunTranscript()
        errorMessage = nil
        isRunning = true
        task = Task {
            do {
                for try await event in runtime.run(profile, messages: conversation) {
                    transcript.apply(event)
                    if case .finished(let all) = event { messages = all }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            isRunning = false
        }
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
        task?.cancel()
        task = nil
        resolve(.deny)
        messages = []
        transcript = RunTranscript()
        errorMessage = nil
        isRunning = false
    }

    private func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision {
        if !spec.alwaysAsks, AgentGrants.tools(for: agent.id).contains(spec.name) { return .allow }
        return await withCheckedContinuation { continuation in
            approval = Approval(call: call, spec: spec, reply: continuation)
        }
    }
}
