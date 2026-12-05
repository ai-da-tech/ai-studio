import Foundation

public enum AgentEvent: Sendable, Equatable {
    case text(String)
    case toolStarted(ToolCall)
    case toolFinished(ToolCall, ToolResult)
    /// The permission gate refused the call; the model is told the user declined.
    case toolDenied(ToolCall)
    /// The model declined to go on. The run ends without running that turn's tools.
    case refused
    /// The whole conversation, including this run's turns, for the caller to store.
    case finished([ModelMessage])
    /// The tokens one model turn took, after it; counted for spend.
    case usage(TokenUsage)
}

public enum AgentError: Error, Equatable {
    case stepLimitReached(Int)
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

    public init(backend: any ModelBackend, tools: [any Tool], gate: any PermissionGate = RiskPolicy()) {
        self.backend = backend
        self.tools = tools
        self.gate = gate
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
        emit: (AgentEvent) -> Void
    ) async throws -> [ModelMessage] {
        let available = tools.filter { profile.toolNames?.contains($0.spec.name) ?? true }
        var transcript = messages
        // What the model sees: within the chosen context, cut once for the run so its own turns stay valid.
        var sent = ContextBudget.fit(messages, system: profile.systemPrompt, tools: available.map(\.spec), limit: profile.context)
        for _ in 0..<profile.maxSteps {
            try Task.checkCancellation()
            let request = ModelRequest(
                model: profile.model,
                system: profile.systemPrompt,
                messages: sent,
                tools: available.map(\.spec),
                maxTokens: profile.maxTokens,
                effort: profile.effort,
                context: profile.context
            )
            var turn: ModelTurn?
            for try await event in backend.stream(request) {
                switch event {
                case .text(let fragment): emit(.text(fragment))
                case .finished(let finished): turn = finished
                }
            }
            guard let turn else { throw AgentError.incompleteTurn }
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
        throw AgentError.stepLimitReached(profile.maxSteps)
    }

    private func execute(_ call: ToolCall, among available: [any Tool], emit: (AgentEvent) -> Void) async -> ToolResult {
        guard let tool = available.first(where: { $0.spec.name == call.name }) else {
            return ToolResult("There is no tool named \(call.name).", isError: true)
        }
        guard await gate.decide(call, spec: tool.spec(for: call.arguments)) == .allow else {
            emit(.toolDenied(call))
            return ToolResult("The user declined this action.", isError: true)
        }
        emit(.toolStarted(call))
        let result: ToolResult
        do {
            result = try await tool.call(call.arguments)
        } catch {
            result = ToolResult("The tool failed: \(error.localizedDescription)", isError: true)
        }
        emit(.toolFinished(call, result))
        return result
    }
}
