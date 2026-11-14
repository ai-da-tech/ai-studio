import Foundation

public enum AgentEvent: Sendable, Equatable {
    case text(String)
    case toolStarted(ToolCall)
    case toolFinished(ToolCall, ToolResult)
    /// The permission gate refused the call; the model is told the user declined.
    case toolDenied(ToolCall)
    /// The whole conversation, including this run's turns, for the caller to store.
    case finished([ModelMessage])
}

public enum AgentError: Error, Equatable {
    case stepLimitReached(Int)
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
        for _ in 0..<profile.maxSteps {
            try Task.checkCancellation()
            let request = ModelRequest(
                model: profile.model,
                system: profile.systemPrompt,
                messages: transcript,
                tools: available.map(\.spec),
                maxTokens: profile.maxTokens
            )
            var text = ""
            var calls: [ToolCall] = []
            for try await event in backend.stream(request) {
                switch event {
                case .text(let fragment):
                    text += fragment
                    emit(.text(fragment))
                case .toolCall(let call):
                    calls.append(call)
                case .finished:
                    break
                }
            }
            transcript.append(ModelMessage(role: .assistant, parts: (text.isEmpty ? [] : [.text(text)]) + calls.map(MessagePart.toolCall)))
            if calls.isEmpty { return transcript }

            var results: [MessagePart] = []
            for call in calls {
                try Task.checkCancellation()
                let result = await execute(call, among: available, emit: emit)
                results.append(.toolResult(callID: call.id, result: result))
            }
            transcript.append(ModelMessage(role: .tool, parts: results))
        }
        throw AgentError.stepLimitReached(profile.maxSteps)
    }

    private func execute(_ call: ToolCall, among available: [any Tool], emit: (AgentEvent) -> Void) async -> ToolResult {
        guard let tool = available.first(where: { $0.spec.name == call.name }) else {
            return ToolResult("There is no tool named \(call.name).", isError: true)
        }
        guard await gate.decide(call, spec: tool.spec) == .allow else {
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
