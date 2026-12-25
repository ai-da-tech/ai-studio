import Synchronization
import Foundation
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

@Test func restrictedMCPDiscoveryDoesNotExposeHiddenTools() async throws {
    let backend = ScriptedBackend([reply("OK")])
    var reader = profile
    reader.toolNames = ["github_read"]
    reader.systemPrompt = ToolLoading.preference(external: false)
    let runtime = AgentRuntime(backend: backend, tools: [
        ToolLoadingTests.Server("github_read", size: 20_000),
        ToolLoadingTests.Server("github_delete", size: 20_000)
    ])
    _ = try await collect(runtime.run(reader, messages: [.user("Read the GitHub issue")]))
    let request = try #require(backend.recorded.first)
    #expect(request.tools.map(\.name) == ["load_tools"])
    #expect(request.tools.first?.description.contains("github_read") == true)
    #expect(request.tools.first?.description.contains("github_delete") == false)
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

private final class FileProbe: Tool {
    let spec: ToolSpec
    let calls = Mutex(0)
    let values: [String]

    init(_ values: [String], name: String = "read_file") {
        spec = ToolSpec(name: name, description: "Test file reads", risk: .read)
        self.values = values
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let index = calls.withLock { count in defer { count += 1 }; return count }
        return ToolResult(values[min(index, values.count - 1)])
    }
}

@Test func unchangedFileIsReadAgainButSentOnce() async throws {
    let source = try String(contentsOfFile: #filePath, encoding: .utf8)
    let probe = FileProbe([source])
    let steps = (1...3).map { use(ToolCall(id: String($0), name: "read_file", arguments: .object([:]))) }
    let backend = ScriptedBackend(steps)
    var events: [AgentEvent] = []
    do {
        for try await event in AgentRuntime(backend: backend, tools: [probe]).run(profile, messages: [.user("check")]) {
            events.append(event)
        }
        Issue.record("A read loop must not finish successfully")
    } catch let pause as RepeatedFileChecks {
        #expect(pause.messages.last?.role == .tool)
    }
    #expect(probe.calls.withLock { $0 } == 3)
    #expect(backend.recorded.count == 3)
    let messages = try #require(backend.recorded.last?.messages)
    let texts = messages.flatMap(\.parts).compactMap { part -> String? in
        if case .toolResult(_, let result) = part { return result.content }
        return nil
    }
    #expect(texts.first == source)
    #expect(texts.last?.contains("unchanged") == true)
    #expect(texts.joined().utf8.count < source.utf8.count + 200)
    #expect(events.filter { if case .toolFinished = $0 { true } else { false } }.count == 3)
}

@Test func changesAndPollingDoNotStopTheRun() async throws {
    let first = String(repeating: "a", count: 2_000)
    for name in ["read_file", "read_run_output"] {
        let probe = FileProbe(name == "read_file" ? [first, first, first + "changed"] : [first], name: name)
        let steps = (1...3).map { use(ToolCall(id: String($0), name: name, arguments: .object([:]))) }
        let backend = ScriptedBackend(steps + [reply("done")])
        _ = try await collect(AgentRuntime(backend: backend, tools: [probe]).run(profile, messages: [.user("check")]))
        #expect(backend.recorded.count == 4)
        let parts = try #require(backend.recorded.last?.messages.last?.parts)
        guard case .toolResult(_, let result) = parts.first else { Issue.record("Missing read"); return }
        #expect(result.content == probe.values.last)
    }
}

@Test func repeatedFailedBatchesStopWithoutDependingOnCallIDs() async throws {
    let turns = (0..<4).map { index in
        use(ToolCall(id: "a\(index)", name: "missingA", arguments: .object([:])),
            ToolCall(id: "b\(index)", name: "missingB", arguments: .object([:])))
    }
    let backend = ScriptedBackend(turns)
    _ = try await collect(AgentRuntime(backend: backend, tools: []).run(profile, messages: [.user("Look")]))
    #expect(backend.recorded.count == 3)
}

@Test func repeatingTheSameFailureStopsBeforeTheStepLimit() async throws {
    let backend = ScriptedBackend([use(ToolCall(id: "1", name: "missing", arguments: .object([:])))])
    let runtime = AgentRuntime(backend: backend, tools: [])
    let events = try await collect(runtime.run(profile, messages: [.user("Look")]))
    #expect(backend.recorded.count == 3)
    #expect(events.contains { if case .finished = $0 { true } else { false } })
}

@Test func budgetAccountingFinishesBeforeAnyToolStarts() async throws {
    let spent = Mutex(0)
    let call = ToolCall(id: "1", name: "missing", arguments: .object([:]))
    let turn = ModelTurn(parts: [.toolCall(call)], stopReason: .toolUse, usage: TokenUsage(input: 90, output: 10))
    let backend = ScriptedBackend([[.finished(turn)]])
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.accountUsage = { usage, _ in
        await Task.yield()
        spent.withLock { $0 += usage.input + usage.output }
    }
    runtime.beforeStep = {
        if spent.withLock({ $0 }) >= 100 { throw CancellationError() }
    }
    var events = 0
    do {
        for try await event in runtime.run(profile, messages: [.user("Look")]) {
            if case .usage = event { events += 1 }
            if case .toolStarted = event { Issue.record("Tool ran after exhausting the budget") }
        }
        Issue.record("Expected to stop")
    } catch is CancellationError {}
    #expect(events == 1)
    #expect(spent.withLock { $0 } == 100)
    #expect(backend.recorded.count == 1)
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

@Test func reviewGuidanceOnlyFollowsSuccessfulEdits() async throws {
    let call = ToolCall(id: "w", name: "write_file")
    for allowed in [true, false] {
        let backend = ScriptedBackend([use(call), reply("Done")])
        var runtime = AgentRuntime(backend: backend, tools: [WriteTool()], gate: RiskPolicy { _, _ in allowed ? .allow : .deny })
        runtime.editReview = "Review the diff"
        let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))
        guard case .toolResult(_, let result) = backend.recorded[1].messages[2].parts[0] else {
            Issue.record("Missing tool result")
            return
        }
        #expect(result.content.contains("Review the diff") == allowed)
        if allowed { #expect(events.contains(.toolFinished(call, ToolResult("written")))) }
    }
}

@Test func automaticReviewReplacesDraftOnceAndLeavesReadOnlyTurnsAlone() async throws {
    let write = ToolCall(id: "w", name: "write_file")
    let backend = ScriptedBackend([use(write), reply("draft"), reply("verified")])
    var runtime = AgentRuntime(backend: backend, tools: [WriteTool()], gate: RiskPolicy { _, _ in .allow })
    runtime.verifyBeforeFinishing = true
    let events = try await collect(runtime.run(profile, messages: [.user("Change it")]))
    #expect(events.contains(.restarted(.verification)))
    #expect(backend.recorded.count == 3)
    guard case .finished(let messages) = events.last else { Issue.record("Missing completion"); return }
    #expect(messages.count == 4)
    #expect(messages.last?.parts == [.text("verified")])
    let read = ScriptedBackend([reply("answer")])
    var plain = AgentRuntime(backend: read, tools: [])
    plain.verifyBeforeFinishing = true
    _ = try await collect(plain.run(profile, messages: [.user("Explain")]))
    #expect(read.recorded.count == 1)
}
