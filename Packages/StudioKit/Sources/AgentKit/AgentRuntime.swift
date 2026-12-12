import Synchronization
import Foundation

public enum AgentEvent: Sendable, Equatable {
    case text(String)
    /// The model thinking before it answers or calls a tool, as it streams; shown, not kept in the conversation.
    case thinking(String)
    case toolStarted(ToolCall)
    case toolFinished(ToolCall, ToolResult)
    /// What a running tool has printed so far — a command's output as it comes.
    case toolOutput(id: String, text: String)
    /// The permission gate refused the call; the model is told the user declined.
    case toolDenied(ToolCall)
    /// The model declined to go on. The run ends without running that turn's tools.
    case refused
    /// The whole conversation, including this run's turns, for the caller to store.
    case finished([ModelMessage])
    /// The tokens one model turn took, after it; counted for spend.
    case usage(TokenUsage)
    /// The conversation grew past most of its context, so its earlier turns were replaced by this summary.
    case compacted(String)
    /// The run used the agent's steps and paused with its work kept; asking again carries on.
    case stepLimitReached(Int)
}

public enum AgentError: Error, Equatable {
    /// The output limit cut a turn off in the middle of a tool call.
    case outputLimitReached
    /// The backend's stream ended without a finished turn.
    case incompleteTurn
}

/// Runs an agent: asks the model, runs the tools it calls through the permission gate,
/// gives it the results and repeats until it answers without calling a tool.
public struct AgentRuntime: Sendable {
    public let backend: any ModelBackend
    public let tools: [any Tool]
    public let gate: any PermissionGate
    public let hooks: (any ToolHooks)?

    public init(backend: any ModelBackend, tools: [any Tool], gate: any PermissionGate = RiskPolicy(), hooks: (any ToolHooks)? = nil) {
        self.backend = backend
        self.tools = tools
        self.gate = gate
        self.hooks = hooks
    }

    /// Cancelling the consuming task stops the run between steps.
    public func run(_ profile: AgentProfile, messages: [ModelMessage]) -> AsyncThrowingStream<AgentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let transcript = try await loop(profile, messages: messages) { continuation.yield($0) }
                    continuation.yield(.finished(transcript))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func loop(
        _ profile: AgentProfile,
        messages: [ModelMessage],
        emit: @escaping @Sendable (AgentEvent) -> Void
    ) async throws -> [ModelMessage] {
        let available = tools.filter { profile.toolNames?.contains($0.spec.name) ?? true }
        let first = ToolLoading.specs(available, conversation: messages)
        var transcript = try await compacted(messages, profile: profile, tools: first, emit: emit)
        // What the model sees: within the context, cut once for the run so its own turns stay valid.
        var sent = ContextBudget.fit(transcript, system: profile.systemPrompt, tools: first, limit: profile.budget)
        for _ in 0..<profile.maxSteps {
            try Task.checkCancellation()
            // Old tool results cleared once they add up: what the model sees and what is kept alike.
            sent = ContextBudget.clearingOldResults(sent)
            transcript = ContextBudget.clearingOldResults(transcript)
            let request = ModelRequest(
                model: profile.model,
                system: profile.systemPrompt,
                messages: sent,
                // MCP servers' tools as the agent loaded them (ToolLoading), from the whole conversation.
                tools: ToolLoading.specs(available, conversation: transcript),
                maxTokens: profile.maxTokens,
                effort: profile.effort,
                context: profile.context
            )
            var turn = try await ask(request, emit: emit)
            // Thinking counts toward the output limit, so a turn can run out in the middle of a tool call (a whole
            // file being written). It is asked once more with room to finish; the cut-off turn isn't kept.
            if turn.stopReason == .maxTokens, !turn.toolCalls.isEmpty, profile.maxTokens < Self.retryOutputLimit,
               let retried = try? await ask(request.with(maxTokens: Self.retryOutputLimit), emit: emit) {
                turn = retried
            }
            if let usage = turn.usage { emit(.usage(usage)) }
            let calls = turn.toolCalls
            switch turn.stopReason {
            case .refusal:
                // Tool calls without results would break the next request, so the turn goes in without them.
                transcript.append(ModelMessage(role: .assistant, parts: turn.parts.filter { if case .toolCall = $0 { false } else { true } }))
                emit(.refused)
                return transcript
            case .maxTokens where !calls.isEmpty:
                throw AgentError.outputLimitReached
            default:
                transcript.append(ModelMessage(role: .assistant, parts: turn.parts))
                sent.append(ModelMessage(role: .assistant, parts: turn.parts))
            }
            if calls.isEmpty { return transcript }

            var results: [MessagePart] = []
            for call in calls {
                try Task.checkCancellation()
                let result = await execute(call, among: available, emit: emit)
                results.append(.toolResult(callID: call.id, result: result))
            }
            transcript.append(ModelMessage(role: .tool, parts: results))
            sent.append(ModelMessage(role: .tool, parts: results))
        }
        // Out of steps: the work so far stays in the conversation, with a note the model sees on the next run,
        // and the user can say to go on.
        let note = ModelMessage(role: .assistant, parts: [.text("[Paused by AI Studio after \(profile.maxSteps) steps; the work above is kept. Asked to continue, I pick up from here.]")])
        transcript.append(note)
        emit(.stepLimitReached(profile.maxSteps))
        return transcript
    }

    /// The output limit a turn cut off in a tool call is asked again with.
    static let retryOutputLimit = 64_000

    private func ask(_ request: ModelRequest, emit: (AgentEvent) -> Void) async throws -> ModelTurn {
        var turn: ModelTurn?
        for try await event in backend.stream(request) {
            switch event {
            case .text(let fragment): emit(.text(fragment))
            case .thinking(let fragment): emit(.thinking(fragment))
            case .finished(let finished): turn = finished
            }
        }
        guard let turn else { throw AgentError.incompleteTurn }
        return turn
    }

    /// The conversation, its earlier turns summed up by the model when it has grown past three quarters of the
    /// context: the summary leads, then the latest turns that fit in a quarter of it, whole.
    /// `force`: summed up now, whatever its size, all but the latest turn — the user's Compact.
    func compacted(_ messages: [ModelMessage], profile: AgentProfile, tools: [ToolSpec], force: Bool = false,
                   emit: (AgentEvent) -> Void) async throws -> [ModelMessage] {
        let budget = profile.budget ?? (force ? 200_000 : 0)
        guard budget > 0, force || ContextBudget.size(messages, system: profile.systemPrompt, tools: tools) > budget * 3 / 4,
              let cut = ContextBudget.compactionCut(messages, keep: force ? 0 : budget / 4) else { return messages }
        let request = ModelRequest(
            model: profile.model,
            system: """
            You write the summary that replaces the earlier part of a conversation between a user and an AI assistant \
            that has tools, so the assistant can carry on without it. Keep what the work needs: what the user wants and \
            any constraints they gave, decisions made and why, files, commands and names that matter, what was done and \
            what it showed, what is left to do, and open questions. Leave out pleasantries and what no longer matters. \
            Write it in the conversation's language, as a compact list under short headings.
            """,
            messages: [.user("The conversation so far:\n\n" + ContextBudget.plainText(messages[..<cut], limit: budget * 2)
                             + "\n\nWrite the summary.")],
            tools: [],
            maxTokens: min(8_000, max(1_000, budget / 10)),
            effort: profile.effort,
            context: profile.context
        )
        var turn: ModelTurn?
        for try await event in backend.stream(request) {
            if case .finished(let finished) = event { turn = finished }
        }
        guard let turn else { return messages }
        if let usage = turn.usage { emit(.usage(usage)) }
        let summary = turn.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return messages }
        emit(.compacted(summary))
        return [.user(ContextBudget.summaryHeading + "\n\n" + summary)] + ContextBudget.withoutOwnBlocks(Array(messages[cut...]))
    }

    /// The conversation summed up now, its latest turn kept whole: what Compact does. Unchanged when it has only one
    /// turn; the summary and the tokens it took come as events.
    public func compact(_ messages: [ModelMessage], profile: AgentProfile) async throws -> (messages: [ModelMessage], events: [AgentEvent]) {
        var events: [AgentEvent] = []
        let compacted = try await compacted(messages, profile: profile, tools: [], force: true) { events.append($0) }
        return (compacted, events)
    }

    private func execute(_ call: ToolCall, among available: [any Tool], emit: @escaping @Sendable (AgentEvent) -> Void) async -> ToolResult {
        // Loading tools only changes what the next step is told: nothing to ask the user about.
        if call.name == ToolLoading.name {
            emit(.toolStarted(call))
            let result = ToolLoading.result(call.arguments, among: available)
            emit(.toolFinished(call, result))
            return result
        }
        guard let tool = available.first(where: { $0.spec.name == call.name }) else {
            return ToolResult("There is no tool named \(call.name).", isError: true)
        }
        switch await gate.decide(call, spec: tool.spec(for: call.arguments)) {
        case .allow: break
        case .deny:
            emit(.toolDenied(call))
            return ToolResult("The user declined this action.", isError: true)
        case .refuse(let reason):
            emit(.toolDenied(call))
            return ToolResult(reason, isError: true)
        }
        emit(.toolStarted(call))
        if let hooks, let reason = await hooks.before(call) {
            let stopped = ToolResult("A hook the user set stopped this call: \(reason)", isError: true)
            emit(.toolFinished(call, stopped))
            return stopped
        }
        var result: ToolResult
        do {
            // A tool that prints as it goes, as the shell does, shows it in the step a few times a second.
            let printed = ToolProgress.Printed(id: call.id, emit: emit)
            result = try await ToolProgress.$report.withValue({ printed.add($0) }) {
                try await tool.call(call.arguments)
            }
        } catch {
            result = ToolResult("The tool failed: \(error.localizedDescription)", isError: true)
        }
        if let hooks { result = await hooks.after(call, result: result) }
        emit(.toolFinished(call, result))
        return result
    }
}

/// How a tool reports what it prints while it runs: the runtime sets `report` around each call.
public enum ToolProgress {
    @TaskLocal public static var report: (@Sendable (String) -> Void)?

    /// A call's output so far, sent on at most four times a second.
    final class Printed: Sendable {
        private struct State {
            var text = ""
            var sentAt: ContinuousClock.Instant?
        }

        let id: String
        let emit: @Sendable (AgentEvent) -> Void
        private let state = Mutex(State())

        init(id: String, emit: @escaping @Sendable (AgentEvent) -> Void) {
            self.id = id
            self.emit = emit
        }

        func add(_ chunk: String) {
            let now = ContinuousClock.now
            let send: String? = state.withLock { state in
                state.text += chunk
                if state.text.count > RunTranscript.outputLimit * 2 { state.text = String(state.text.suffix(RunTranscript.outputLimit)) }
                guard state.sentAt.map({ now - $0 >= .milliseconds(250) }) ?? true else { return nil }
                state.sentAt = now
                return state.text
            }
            if let send { emit(.toolOutput(id: id, text: send)) }
        }
    }
}
