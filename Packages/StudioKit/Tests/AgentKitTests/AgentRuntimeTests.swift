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

/// A turn that answers with text.
private func reply(_ fragments: String...) -> [ModelEvent] {
    fragments.map(ModelEvent.text) + [.finished(ModelTurn(parts: [.text(fragments.joined())], stopReason: .endTurn))]
}

/// A turn that only calls tools.
private func use(_ calls: ToolCall...) -> [ModelEvent] {
    [.finished(ModelTurn(parts: calls.map(MessagePart.toolCall), stopReason: .toolUse))]
}

private func collect(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> [AgentEvent] {
    var events: [AgentEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

private let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "Be brief.", model: "test-model")

@Test func answerWithoutToolsFinishesInOneTurn() async throws {
    let backend = ScriptedBackend([reply("Hel", "lo")])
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
        use(call),
        reply("Got ping")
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
    let backend = ScriptedBackend([use(call), reply("OK")])
    let runtime = AgentRuntime(backend: backend, tools: [WriteTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))

    #expect(events.contains(.toolDenied(call)))
    #expect(!events.contains(.toolStarted(call)))
    guard case .toolResult(_, let result) = backend.recorded[1].messages[2].parts[0] else { Issue.record("No tool result"); return }
    #expect(result.isError)
}

@Test func askingTheUserCanAllowARiskyTool() async throws {
    let call = ToolCall(id: "w", name: "write_file")
    let backend = ScriptedBackend([use(call), reply("Done")])
    let runtime = AgentRuntime(backend: backend, tools: [WriteTool()], gate: RiskPolicy { _, _ in .allow })

    let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))

    #expect(events.contains(.toolFinished(call, ToolResult("written"))))
}

@Test func unknownToolReturnsAnErrorToTheModel() async throws {
    let call = ToolCall(id: "x", name: "missing")
    let backend = ScriptedBackend([use(call), reply("Sorry")])
    let runtime = AgentRuntime(backend: backend, tools: [])

    _ = try await collect(runtime.run(profile, messages: [.user("Go")]))

    guard case .toolResult(_, let result) = backend.recorded[1].messages[2].parts[0] else { Issue.record("No tool result"); return }
    #expect(result.isError)
}

@Test func theStepLimitPausesAnEndlessAgentAndKeepsItsWork() async throws {
    let backend = ScriptedBackend([use(ToolCall(id: "1", name: "echo"))])
    var limited = profile
    limited.maxSteps = 3
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(limited, messages: [.user("Loop")]))
    #expect(backend.recorded.count == 3)
    #expect(events.contains(.stepLimitReached(3)))
    guard case .finished(let transcript) = events.last else { Issue.record("No finished event"); return }
    // The question, three calls with their results, and the note the model reads when asked to go on.
    #expect(transcript.count == 8)
    #expect(transcript.last?.role == .assistant && transcript.last?.text.contains("Paused by AI Studio after 3 steps") == true)
}

@Test func profileLimitsTheToolsOffered() async throws {
    let backend = ScriptedBackend([reply("Hi")])
    var reader = profile
    reader.toolNames = ["echo"]
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool(), WriteTool()])

    _ = try await collect(runtime.run(reader, messages: [.user("Hi")]))

    #expect(backend.recorded[0].tools.map(\.name) == ["echo"])
}

@Test func providerBlocksStayInTheirPlace() async throws {
    let thinking = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("thinking"), "signature": .string("s")]))
    let call = ToolCall(id: "1", name: "echo", arguments: .object(["text": .string("a")]))
    let backend = ScriptedBackend([
        [.finished(ModelTurn(parts: [thinking, .toolCall(call)], stopReason: .toolUse))],
        reply("Done")
    ])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    _ = try await collect(runtime.run(profile, messages: [.user("Go")]))

    #expect(backend.recorded[1].messages[1].parts == [thinking, .toolCall(call)])
}

@Test func aRefusalEndsTheRunWithoutRunningTools() async throws {
    let call = ToolCall(id: "1", name: "echo")
    let backend = ScriptedBackend([[.finished(ModelTurn(parts: [.text("I can't"), .toolCall(call)], stopReason: .refusal))]])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Go")]))

    #expect(events.contains(.refused))
    #expect(!events.contains(.toolStarted(call)))
    guard case .finished(let transcript) = events.last else { Issue.record("No finished event"); return }
    #expect(transcript.last?.parts == [.text("I can't")])
}

@Test func aRefusalWithNothingSaidStillLeavesAMessage() async throws {
    let call = ToolCall(id: "1", name: "echo")
    let backend = ScriptedBackend([[.finished(ModelTurn(parts: [.toolCall(call)], stopReason: .refusal))]])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Go")]))

    guard case .finished(let transcript) = events.last else { Issue.record("No finished event"); return }
    #expect(transcript.last?.role == .assistant)
    #expect(transcript.last?.parts == [.text("[The model declined to go on.]")])
}

@Test func aToolCallCutOffByTheOutputLimitDoesNotRun() async throws {
    let call = ToolCall(id: "1", name: "echo")
    let backend = ScriptedBackend([[.finished(ModelTurn(parts: [.toolCall(call)], stopReason: .maxTokens))]])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    await #expect(throws: AgentError.outputLimitReached) {
        _ = try await collect(runtime.run(profile, messages: [.user("Go")]))
    }
    // It was asked once more with room to finish before giving up.
    #expect(backend.recorded.map(\.maxTokens) == [profile.maxTokens, AgentRuntime.retryOutputLimit])
}

@Test func aToolCallCutOffByTheOutputLimitIsAskedAgainWithRoom() async throws {
    let call = ToolCall(id: "1", name: "echo")
    let backend = ScriptedBackend([
        [.finished(ModelTurn(parts: [.toolCall(ToolCall(id: "0", name: "echo"))], stopReason: .maxTokens))],
        use(call),
        reply("Done"),
    ])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool()])

    let events = try await collect(runtime.run(profile, messages: [.user("Go")]))
    #expect(events.contains(.toolStarted(call)))
    guard case .finished(let transcript) = events.last else { Issue.record("No finished event"); return }
    // The cut-off turn isn't kept: the retried one is.
    #expect(transcript[1].parts == [.toolCall(call)])
}

@Test func aToolThatAlwaysAsksIsNeverRunUnasked() async {
    let screenshot = ToolSpec(name: "screenshot", description: "", risk: .read, alwaysAsks: true)
    let asked = Mutex(false)
    let policy = RiskPolicy { _, _ in
        asked.withLock { $0 = true }
        return .deny
    }
    #expect(await policy.decide(ToolCall(id: "1", name: "screenshot"), spec: screenshot) == .deny)
    #expect(asked.withLock { $0 })
}

@Test func toolRisksAreOrdered() {
    #expect(ToolRisk.read < .write)
    #expect(ToolRisk.write < .external)
}

private struct StopWrites: ToolHooks {
    func before(_ call: ToolCall) async -> String? { call.name == "write_file" ? "Generated file." : nil }
    func after(_ call: ToolCall, result: ToolResult) async -> ToolResult { ToolResult(result.content + " (checked)") }
}

@Test func hooksStopACallOrAddToItsResult() async throws {
    let backend = ScriptedBackend([
        [.finished(ModelTurn(parts: [.toolCall(ToolCall(id: "a", name: "write_file", arguments: .object([:]))),
                                     .toolCall(ToolCall(id: "b", name: "echo", arguments: .object(["text": .string("hi")])))], stopReason: .toolUse))],
        [.finished(ModelTurn(parts: [.text("ok")], stopReason: .endTurn))],
    ])
    let runtime = AgentRuntime(backend: backend, tools: [EchoTool(), WriteTool()], gate: RiskPolicy(autoAllow: .write), hooks: StopWrites())
    for try await _ in runtime.run(AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "", model: "m"), messages: [.user("go")]) {}
    let results = backend.recorded[1].messages.last?.parts ?? []
    #expect(results == [
        .toolResult(callID: "a", result: ToolResult("A hook the user set stopped this call: Generated file.", isError: true)),
        .toolResult(callID: "b", result: ToolResult("hi (checked)")),
    ])
}

/// Prints twice with a pause, through `ToolProgress`, as the shell does.
struct PrintingTool: Tool {
    var spec = ToolSpec(name: "printing", description: "Prints as it goes.", risk: .read)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        ToolProgress.report?("one\n")
        try await Task.sleep(for: .milliseconds(300))
        ToolProgress.report?("two\n")
        return ToolResult("one\ntwo\n")
    }
}

@Test func aToolsOutputComesWhileItRuns() async throws {
    let call = ToolCall(id: "1", name: "printing", arguments: .object([:]))
    let runtime = AgentRuntime(backend: ScriptedBackend([use(call), reply("ok")]), tools: [PrintingTool()])
    let events = try await collect(runtime.run(profile, messages: [.user("go")]))
    let printed = events.compactMap { event -> String? in
        if case .toolOutput(let id, let text) = event, id == "1" { return text }
        return nil
    }
    #expect(printed == ["one\n", "one\ntwo\n"])
}

/// A server's tools past the threshold: the first step gets `load_tools`, the step after it the tool it loaded,
/// and the tool answers when called.
@Test func serverToolsLoadedByTheAgentReachTheNextStep() async throws {
    let load = ToolCall(id: "1", name: "load_tools", arguments: .object(["names": .array([.string("tool_4")])]))
    let use = ToolCall(id: "2", name: "tool_4", arguments: .object([:]))
    let backend = ScriptedBackend([
        [.finished(ModelTurn(parts: [.toolCall(load)], stopReason: .toolUse))],
        [.finished(ModelTurn(parts: [.toolCall(use)], stopReason: .toolUse))],
        reply("Done."),
    ])
    let tools: [any Tool] = [EchoTool()] + (0..<10).map { ToolLoadingTests.Server("tool_\($0)", size: 3_000) }
    let runtime = AgentRuntime(backend: backend, tools: tools)
    let events = try await collect(runtime.run(profile, messages: [.user("Look at an issue.")]))
    let sent = backend.recorded.map { $0.tools.map(\.name) }
    #expect(sent[0] == ["echo", "load_tools"])
    #expect(sent[1] == ["echo", "load_tools", "tool_4"])
    let answered = events.compactMap { event -> ToolResult? in if case .toolFinished(let call, let result) = event, call.id == "2" { result } else { nil } }
    #expect(answered.first?.content == "ok")
}

@Test func repeatingTheSameFailureStopsBeforeTheStepLimit() async throws {
    let backend = ScriptedBackend([use(ToolCall(id: "1", name: "missing", arguments: .object([:])))])
    let runtime = AgentRuntime(backend: backend, tools: [])
    let events = try await collect(runtime.run(profile, messages: [.user("Look")]))
    #expect(backend.recorded.count == 3)
    #expect(events.contains { if case .finished = $0 { true } else { false } })
}

@Test func stepGateCanCancelBeforeAToolBatch() async throws {
    let backend = ScriptedBackend([use(ToolCall(id: "1", name: "missing", arguments: .object([:])))])
    let calls = Mutex(0)
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.beforeStep = {
        if calls.withLock({ $0 += 1; return $0 }) == 2 { throw CancellationError() }
    }
    do {
        _ = try await collect(runtime.run(profile, messages: [.user("Look")]))
        Issue.record("Cancellation must end the run")
    } catch is CancellationError {}
    #expect(backend.recorded.count == 1)
}

@Test func alternatingToolFailuresStopAfterThreeCycles() async throws {
    let backend = ScriptedBackend((0..<10).map {
        use(ToolCall(id: String($0), name: $0.isMultiple(of: 2) ? "missingA" : "missingB", arguments: .object([:])))
    })
    let runtime = AgentRuntime(backend: backend, tools: [])
    _ = try await collect(runtime.run(profile, messages: [.user("Look")]))
    #expect(backend.recorded.count == 6)
}
