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

    /// The project's folder on this Mac, where the agent works; nil for projects whose files aren't here.
    let folder: URL?
    /// Who answers the next question.
    var agent: AgentProfile
    private(set) var turns: [Turn] = []
    private(set) var isRunning = false
    private(set) var approval: Approval?
    /// The conversation so far as the model sees it, so a follow-up continues it.
    private var messages: [ModelMessage] = []
    private var task: Task<Void, Never>?

    init(agent: AgentProfile = .general, folder: URL? = nil) {
        self.agent = agent
        self.folder = folder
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
        if let folder {
            profile.systemPrompt += "\n\nThe project is in \(folder.path(percentEncoded: false)). Work there unless asked otherwise."
        }
        let runtime = AgentRuntime(
            backend: provider.backend(apiKey: apiKey),
            tools: BuiltinTools.all(),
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
        }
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

/// Each project's conversation, kept while AI Studio runs so switching projects doesn't lose it.
@MainActor
@Observable
final class ProjectChats {
    private var sessions: [Project.ID: AgentSession] = [:]

    func session(for project: Project) -> AgentSession {
        if let session = sessions[project.id] { return session }
        let folder: URL? = if case .local(let path) = project.environment { URL(filePath: path) } else { nil }
        let first = AgentProfile.builtIn.first { project.agentIDs.contains($0.id) } ?? .general
        let session = AgentSession(agent: first, folder: folder)
        sessions[project.id] = session
        return session
    }
}
