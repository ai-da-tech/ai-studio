import Synchronization
import Testing
@testable import AgentKit

/// Plays one scripted reply per model turn and records the requests it got.
final class ScriptedBackend: ModelBackend {
    let turns: [[ModelEvent]]
    let requests = Mutex<[ModelRequest]>([])

    init(_ turns: [[ModelEvent]]) {
        self.turns = turns
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        let index = requests.withLock { requests in
            requests.append(request)
            return requests.count - 1
        }
        let events = turns[min(index, turns.count - 1)]
        return AsyncThrowingStream { continuation in
            events.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    var recorded: [ModelRequest] { requests.withLock { $0 } }
}

struct EchoTool: Tool {
    var spec = ToolSpec(name: "echo", description: "Repeats the text.", risk: .read)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        ToolResult(arguments["text"]?.stringValue ?? "")
    }
}

struct WriteTool: Tool {
    var spec = ToolSpec(name: "write_file", description: "Writes a file.", risk: .write)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        ToolResult("written")
    }
}

private func collect(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> [AgentEvent] {
    var events: [AgentEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

private let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "Be brief.", model: "test-model")

@Test func answerWithoutToolsFinishesInOneTurn() async throws {
    let backend = ScriptedBackend([[.text("Hel"), .text("lo"), .finished(.endTurn)]])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Hi")]))

    #expect(events.prefix(2) == [.text("Hel"), .text("lo")])
    guard case .finished(let transcript) = events.last else { Issue.record("No finished event"); return }
    #expect(transcript.count == 2)
    #expect(transcript.last?.text == "Hello")
    #expect(backend.recorded.count == 1)
    #expect(backend.recorded[0].system == "Be brief.")
    #expect(backend.recorded[0].tools.map(\.name) == ["echo"])
}

@Test func toolResultGoesBackToTheModel() async throws {
    let call = ToolCall(id: "1", name: "echo", arguments: .object(["text": .string("ping")]))
    let backend = ScriptedBackend([
        [.toolCall(call), .finished(.toolUse)],
        [.text("Got ping"), .finished(.endTurn)]
    ])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Echo ping")]))

    #expect(events.contains(.toolStarted(call)))
    #expect(events.contains(.toolFinished(call, ToolResult("ping"))))
    let second = backend.recorded[1].messages
    #expect(second.count == 3)
    #expect(second[2] == ModelMessage(role: .tool, parts: [.toolResult(callID: "1", result: ToolResult("ping"))]))
}

@Test func riskyToolIsDeniedByDefault() async throws {
    let call = ToolCall(id: "w", name: "write_file")
    let backend = ScriptedBackend([[.toolCall(call), .finished(.toolUse)], [.text("OK"), .finished(.endTurn)]])
    let runtime = AgentRuntime(backend: backend, tools: [WriteTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))

    #expect(events.contains(.toolDenied(call)))
    #expect(!events.contains(.toolStarted(call)))
    guard case .toolResult(_, let result) = backend.recorded[1].messages[2].parts[0] else { Issue.record("No tool result"); return }
    #expect(result.isError)
}

@Test func askingTheUserCanAllowARiskyTool() async throws {
    let call = ToolCall(id: "w", name: "write_file")
    let backend = ScriptedBackend([[.toolCall(call), .finished(.toolUse)], [.text("Done"), .finished(.endTurn)]])
    let runtime = AgentRuntime(backend: backend, tools: [WriteTool()], gate: RiskPolicy { _, _ in .allow })

    let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))

    #expect(events.contains(.toolFinished(call, ToolResult("written"))))
}

@Test func unknownToolReturnsAnErrorToTheModel() async throws {
    let call = ToolCall(id: "x", name: "missing")
    let backend = ScriptedBackend([[.toolCall(call), .finished(.toolUse)], [.text("Sorry"), .finished(.endTurn)]])
    let runtime = AgentRuntime(backend: backend, tools: [])

    _ = try await collect(runtime.run(profile, messages: [.user("Go")]))

    guard case .toolResult(_, let result) = backend.recorded[1].messages[2].parts[0] else { Issue.record("No tool result"); return }
    #expect(result.isError)
}

@Test func stepLimitStopsAnEndlessAgent() async throws {
    let backend = ScriptedBackend([[.toolCall(ToolCall(id: "1", name: "echo")), .finished(.toolUse)]])
    var limited = profile
    limited.maxSteps = 3
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    await #expect(throws: AgentError.stepLimitReached(3)) {
        _ = try await collect(runtime.run(limited, messages: [.user("Loop")]))
    }
    #expect(backend.recorded.count == 3)
}

@Test func profileLimitsTheToolsOffered() async throws {
    let backend = ScriptedBackend([[.text("Hi"), .finished(.endTurn)]])
    var reader = profile
    reader.toolNames = ["echo"]
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool(), WriteTool()])

    _ = try await collect(runtime.run(reader, messages: [.user("Hi")]))

    #expect(backend.recorded[0].tools.map(\.name) == ["echo"])
}

@Test func toolRisksAreOrdered() {
    #expect(ToolRisk.read < .write)
    #expect(ToolRisk.write < .external)
}
