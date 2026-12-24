import Foundation
import Synchronization
import Testing
@testable import AgentKit

/// A provider error as a test makes it: transient or not, with a wait it asks for.
private struct Flaky: TransientError, LocalizedError {
    var isTransient = true
    var retryAfter: TimeInterval?
    var message = "overloaded"
    var errorDescription: String? { message }
}

/// Plays one scripted try per request: its events, then an error if it has one.
private final class TryingBackend: ModelBackend {
    let tries: [(events: [ModelEvent], error: (any Error)?)]
    let count = Mutex(0)
    let models = Mutex<[String]>([])

    init(_ tries: [(events: [ModelEvent], error: (any Error)?)]) {
        self.tries = tries
    }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        models.withLock { $0.append(request.model) }
        let index = count.withLock { count in
            defer { count += 1 }
            return count
        }
        let attempt = tries[min(index, tries.count - 1)]
        return AsyncThrowingStream { continuation in
            attempt.events.forEach { continuation.yield($0) }
            if let error = attempt.error { continuation.finish(throwing: error) } else { continuation.finish() }
        }
    }

    var asked: Int { count.withLock { $0 } }
}

private let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "Be brief.", model: "test-model")

private func done(_ text: String) -> [ModelEvent] {
    [.text(text), .finished(ModelTurn(parts: [.text(text)], stopReason: .endTurn, usage: TokenUsage(input: 10, output: 2)))]
}

private func collect(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> [AgentEvent] {
    var events: [AgentEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

@Test func anOverloadedProviderIsAskedAgainAfterAWait() async throws {
    let backend = TryingBackend([
        ([.text("Half an ans")], Flaky(retryAfter: 7)),
        ([], Flaky()),
        (done("The answer."), nil),
    ])
    let waits = Mutex<[TimeInterval]>([])
    var runtime = AgentRuntime(backend: backend, tools: [])
    let inputs = Mutex<[RequestEstimate]>([])
    runtime.observeRequest = { value in inputs.withLock { $0.append(value) } }
    runtime.pause = { seconds in waits.withLock { $0.append(seconds) } }

    let events = try await collect(runtime.run(profile, messages: [.user("Hi")]))

    #expect(backend.asked == 3)
    let estimates = inputs.withLock { $0 }
    #expect(estimates.count == 3)
    #expect(estimates.first?.retries == 0)
    #expect(estimates.dropFirst().allSatisfy { $0.retries == $0.total && $0.total > 0 })
    // As long as the provider asked first, then longer each time.
    #expect(waits.withLock { $0 } == [7, 4])
    #expect(events.contains(.restarted(.failed(message: "overloaded", attempt: 1, of: Retry.attempts, after: 7))))
    var transcript = RunTranscript()
    events.forEach { transcript.apply($0) }
    // What the failed try streamed is taken back.
    #expect(transcript.text == "The answer.")
}

@Test func anErrorNotWorthAnotherTryEndsTheRun() async {
    let backend = TryingBackend([([], Flaky(isTransient: false, message: "invalid x-api-key"))])
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.pause = { _ in Issue.record("waited for an error that won't pass") }

    await #expect(throws: Flaky.self) { _ = try await collect(runtime.run(profile, messages: [.user("Hi")])) }
    #expect(backend.asked == 1)
}

@Test func triesEndAfterTheirLimit() async {
    let backend = TryingBackend([([], URLError(.networkConnectionLost))])
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.pause = { _ in }

    await #expect(throws: URLError.self) { _ = try await collect(runtime.run(profile, messages: [.user("Hi")])) }
    #expect(backend.asked == Retry.attempts + 1)
}

@Test func theNumberOfTriesIsTheOneSet() {
    #expect(Retry.delay(for: URLError(.timedOut), attempt: 0, attempts: 0) == nil)
    #expect(Retry.delay(for: URLError(.timedOut), attempt: 1, attempts: 2) == 4)
    #expect(Retry.delay(for: URLError(.timedOut), attempt: 2, attempts: 2) == nil)
}

@Test func aTurnCutOffByTheOutputLimitIsCountedAndTakenBack() async throws {
    let cut = ModelTurn(parts: [.text("Writing it"), .toolCall(ToolCall(id: "0", name: "echo"))], stopReason: .maxTokens,
                        usage: TokenUsage(input: 100, output: 32_000))
    let backend = TryingBackend([([.text("Writing it"), .finished(cut)], nil), (done("Done."), nil)])
    let runtime = AgentRuntime(backend: backend, tools: [])

    let events = try await collect(runtime.run(profile, messages: [.user("Write it")]))

    // What the cut-off turn spent counts too.
    #expect(events.filter { if case .usage = $0 { true } else { false } }.count == 2)
    #expect(events.contains(.restarted(.outputLimit(AgentRuntime.retryOutputLimit))))
    var transcript = RunTranscript()
    events.forEach { transcript.apply($0) }
    #expect(transcript.text == "Done.")
}

@Test func aConversationTooLongIsAskedAgainWithOldResultsCleared() async throws {
    let big = String(repeating: "line of a big file\n", count: 400)
    let conversation: [ModelMessage] = [.user("Read them")]
        + (0..<3).flatMap { index -> [ModelMessage] in [
            ModelMessage(role: .assistant, parts: [.toolCall(ToolCall(id: "\(index)", name: "read"))]),
            ModelMessage(role: .tool, parts: [.toolResult(callID: "\(index)", result: ToolResult(big))]),
        ] }
    struct TooLong: Error, CustomStringConvertible { var description: String { "invalid_request_error: prompt is too long" } }
    let backend = TryingBackend([([], TooLong()), (done("Read."), nil)])
    let runtime = AgentRuntime(backend: backend, tools: [])

    let events = try await collect(runtime.run(profile, messages: conversation))

    #expect(events.contains(.restarted(.contextFull)))
    guard case .finished(let kept) = events.last else { Issue.record("no end"); return }
    let results = kept.flatMap(\.parts).compactMap { if case .toolResult(_, let result) = $0 { result.content } else { nil } }
    #expect(results.filter { $0.hasPrefix(ContextBudget.clearedMark) }.count == 2)
    #expect(results.last == big)
}

@Test func aRestartTakesBackOnlyTheTurnUnderWay() {
    var transcript = RunTranscript()
    transcript.apply(.thinking("First, the file."))
    transcript.apply(.text("Reading it."))
    let read = ToolCall(id: "1", name: "read_file")
    transcript.apply(.toolStarted(read))
    transcript.apply(.toolFinished(read, ToolResult("…")))
    transcript.apply(.thinking("Now the fix."))
    transcript.apply(.text("The fix is"))
    transcript.apply(.restarted(.failed(message: "overloaded", attempt: 1, of: 4, after: 2)))

    #expect(transcript.restart != nil)
    #expect(transcript.text.isEmpty)
    #expect(transcript.thoughts.map(\.text) == ["First, the file.", "Reading it."])
    transcript.apply(.text("The fix is one line."))
    #expect(transcript.restart == nil)
}

/// Counts how many of its calls run at once.
private final class Overlap: Sendable {
    let running = Mutex(0)
    let most = Mutex(0)

    func run() async throws {
        let now = running.withLock { $0 += 1; return $0 }
        most.withLock { $0 = max($0, now) }
        try await Task.sleep(for: .milliseconds(80))
        running.withLock { $0 -= 1 }
    }
}

private struct Look: Tool {
    let overlap: Overlap
    var spec = ToolSpec(name: "look", description: "", risk: .read)
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await overlap.run()
        return ToolResult("saw " + (arguments["at"]?.stringValue ?? ""))
    }
}

private struct Change: Tool {
    let overlap: Overlap
    var spec = ToolSpec(name: "change", description: "", risk: .write)
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await overlap.run()
        return ToolResult("changed")
    }
}

@Test func callsThatOnlyLookRunTogetherAndChangesAlone() async throws {
    let looks = Overlap(), changes = Overlap()
    let calls = ["a", "b", "c"].map { ToolCall(id: $0, name: "look", arguments: .object(["at": .string($0)])) }
        + ["x", "y"].map { ToolCall(id: $0, name: "change") }
    let backend = TryingBackend([
        ([.finished(ModelTurn(parts: calls.map(MessagePart.toolCall), stopReason: .toolUse))], nil),
        (done("Done."), nil),
    ])
    let runtime = AgentRuntime(backend: backend, tools: [Look(overlap: looks), Change(overlap: changes)], gate: RiskPolicy { _, _ in .allow })

    let events = try await collect(runtime.run(profile, messages: [.user("Go")]))

    #expect(looks.most.withLock { $0 } == 3)
    #expect(changes.most.withLock { $0 } == 1)
    guard case .finished(let kept) = events.last else { Issue.record("no end"); return }
    // Results in the order the calls came, whatever order they finished in.
    let results = kept.flatMap(\.parts).compactMap { if case .toolResult(let id, _) = $0 { id } else { nil } }
    #expect(results == ["a", "b", "c", "x", "y"])
}

@Test func cuttingTheConversationKeepsReasoningButNotClaudesThinking() {
    let reasoning = MessagePart.opaque(provider: MessagePart.reasoningProvider, block: .object(["text": .string("Hmm")]))
    let thinking = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("thinking")]))
    let cut = ContextBudget.withoutOwnBlocks([ModelMessage(role: .assistant, parts: [reasoning, thinking, .text("A")]), .user("And now?")])
    #expect(cut[0].parts == [reasoning, .text("A")])
}

@Test func aLongReportKeepsItsBeginningAndEnd() {
    let report = "FINDINGS " + String(repeating: "x", count: 50_000) + " CONCLUSION"
    let short = ContextBudget.report(report, limit: 3_000)
    #expect(short.hasPrefix("FINDINGS") && short.hasSuffix("CONCLUSION"))
    #expect(short.count < 3_200 && short.contains("characters of the report left out"))
    #expect(ContextBudget.report("short") == "short")
}

@Test func aToolCallShowsWhileTheModelWritesIt() {
    var transcript = RunTranscript()
    transcript.apply(.text("Writing the file."))
    transcript.apply(.toolPreparing(id: "w", name: "write_file", inputSoFar: 0))
    #expect(transcript.steps.first?.isPreparing == true)
    #expect(transcript.thoughts.map(\.text) == ["Writing the file."])
    transcript.apply(.toolPreparing(id: "w", name: "write_file", inputSoFar: 4_096))
    #expect(transcript.steps.count == 1 && transcript.steps[0].inputSoFar == 4_096)
    let call = ToolCall(id: "w", name: "write_file", arguments: .object(["path": .string("a.swift"), "content": .string("let a = 1")]))
    transcript.apply(.toolStarted(call))
    #expect(transcript.steps.count == 1)
    #expect(transcript.steps[0].isPreparing == false && transcript.steps[0].subject == "a.swift")
    #expect(transcript.steps[0].changes.count == 1)
    // A restart takes back a call still being written.
    transcript.apply(.toolFinished(call, ToolResult("ok")))
    transcript.apply(.toolPreparing(id: "x", name: "write_file", inputSoFar: 0))
    transcript.apply(.restarted(.outputLimit(64_000)))
    #expect(transcript.steps.map(\.id) == ["w"])
}

@Test func aRestartWhileACallIsWrittenTakesBackItsNoteToo() {
    var transcript = RunTranscript()
    transcript.apply(.thinking("Plan it."))
    transcript.apply(.text("I'll write the file."))
    transcript.apply(.toolPreparing(id: "w", name: "write_file", inputSoFar: 0))
    transcript.apply(.restarted(.failed(message: "overloaded", attempt: 1, of: 4, after: 2)))
    #expect(transcript.thoughts.isEmpty && transcript.steps.isEmpty)
}

@Test func aTurnThatCameWholeIsntAskedAgainWhenTheConnectionDropsAfter() async throws {
    let backend = TryingBackend([(done("Done."), URLError(.networkConnectionLost))])
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.pause = { _ in Issue.record("asked again") }
    let events = try await collect(runtime.run(profile, messages: [.user("Hi")]))
    #expect(backend.asked == 1)
    #expect(events.filter { if case .usage = $0 { true } else { false } }.count == 1)
}

@Test func aModelThatCantWriteLongerEndsAtTheOutputLimit() async {
    let cut = ModelTurn(parts: [.toolCall(ToolCall(id: "0", name: "echo"))], stopReason: .maxTokens)
    let backend = TryingBackend([([.finished(cut)], nil), ([], Flaky(isTransient: false, message: "max_tokens: 64000 > 32000"))])
    let runtime = AgentRuntime(backend: backend, tools: [])
    await #expect(throws: AgentError.outputLimitReached) { _ = try await collect(runtime.run(profile, messages: [.user("Go")])) }
}

@Test func anotherRefusalOnTheOutputLimitRetryIsToldAsItself() async {
    let cut = ModelTurn(parts: [.toolCall(ToolCall(id: "0", name: "echo"))], stopReason: .maxTokens)
    let revoked = Flaky(isTransient: false, message: "invalid x-api-key")
    let backend = TryingBackend([([.finished(cut)], nil), ([], revoked)])
    let runtime = AgentRuntime(backend: backend, tools: [])
    await #expect(throws: Flaky.self) { _ = try await collect(runtime.run(profile, messages: [.user("Go")])) }
}

@Test func afterAContextRetryTheOutputLimitRetrySendsTheClearedConversation() async throws {
    let big = String(repeating: "line of a big file\n", count: 400)
    let conversation: [ModelMessage] = [.user("Read them")]
        + (0..<3).flatMap { index -> [ModelMessage] in [
            ModelMessage(role: .assistant, parts: [.toolCall(ToolCall(id: "\(index)", name: "read"))]),
            ModelMessage(role: .tool, parts: [.toolResult(callID: "\(index)", result: ToolResult(big))]),
        ] }
    struct TooLong: Error, CustomStringConvertible { var description: String { "prompt is too long" } }
    let cut = ModelTurn(parts: [.toolCall(ToolCall(id: "9", name: "echo"))], stopReason: .maxTokens)
    final class Recording: ModelBackend {
        let inner: TryingBackend
        let sizes = Mutex<[Int]>([])
        init(_ inner: TryingBackend) { self.inner = inner }
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
            sizes.withLock { $0.append(ContextBudget.size(request.messages, system: "", tools: [])) }
            return inner.stream(request)
        }
    }
    let backend = Recording(TryingBackend([([], TooLong()), ([.finished(cut)], nil), (done("Done."), nil)]))
    let runtime = AgentRuntime(backend: backend, tools: [])
    _ = try await collect(runtime.run(profile, messages: conversation))
    let sizes = backend.sizes.withLock { $0 }
    #expect(sizes.count == 3)
    #expect(sizes[2] == sizes[1] && sizes[1] < sizes[0])
}

private struct Writers: Tool {
    let overlap: Overlap
    var spec = ToolSpec(name: "run_subagents", description: "", risk: .read)
    func runsAlone(_ arguments: JSONValue) -> Bool { arguments["writes"] == .bool(true) }
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await overlap.run()
        return ToolResult("done")
    }
}

@Test func callsThatRunAloneDoEvenWhenTheyOnlyRead() async throws {
    let overlap = Overlap()
    let calls = ["a", "b"].map { ToolCall(id: $0, name: "run_subagents", arguments: .object(["writes": .bool(true)])) }
    let backend = TryingBackend([
        ([.finished(ModelTurn(parts: calls.map(MessagePart.toolCall), stopReason: .toolUse))], nil),
        (done("Done."), nil),
    ])
    let runtime = AgentRuntime(backend: backend, tools: [Writers(overlap: overlap)], gate: RiskPolicy { _, _ in .allow })
    _ = try await collect(runtime.run(profile, messages: [.user("Go")]))
    #expect(overlap.most.withLock { $0 } == 1)
}

@Test func aConversationTooLongWithNothingToClearIsSummedUp() async throws {
    let conversation: [ModelMessage] = [.user("First question"), ModelMessage(role: .assistant, parts: [.text("First answer")]), .user("Second")]
    struct TooLong: Error, CustomStringConvertible { var description: String { "invalid_request_error: prompt is too long" } }
    let backend = TryingBackend([([], TooLong()), (done("- They asked a first question."), nil), (done("Second answer."), nil)])
    let runtime = AgentRuntime(backend: backend, tools: [])

    let events = try await collect(runtime.run(profile, messages: conversation))

    #expect(events.contains(.restarted(.contextFull)))
    #expect(events.contains(.compacted("- They asked a first question.")))
    guard case .finished(let kept) = events.last else { Issue.record("no end"); return }
    #expect(kept.first?.text.hasPrefix(ContextBudget.summaryHeading) == true)
    #expect(kept.last?.text == "Second answer.")
}

@Test func aTurnCutOffWhileThinkingIsAskedAgainWithRoom() async throws {
    let thinking = MessagePart.opaque(provider: "anthropic", block: .object(["type": .string("thinking"), "thinking": .string("Hmm"), "signature": .string("s")]))
    let backend = TryingBackend([
        ([.finished(ModelTurn(parts: [thinking], stopReason: .maxTokens))], nil),
        ([.finished(ModelTurn(parts: [thinking], stopReason: .maxTokens))], nil),
    ])
    let runtime = AgentRuntime(backend: backend, tools: [])

    let events = try await collect(runtime.run(profile, messages: [.user("Think hard")]))

    #expect(events.contains(.restarted(.outputLimit(AgentRuntime.retryOutputLimit))))
    guard case .finished(let kept) = events.last else { Issue.record("no end"); return }
    // Still nothing said: the turn says why instead of going in empty.
    #expect(kept.last?.role == .assistant)
    #expect(kept.last?.text.contains("cut off by the output limit") == true)
}

@Test func fallbackOnlyAfterTransientFailures() async throws {
    let failures = Array(repeating: (events: [ModelEvent.text("discard")], error: Flaky() as (any Error)?), count: Retry.attempts + 1)
    let backend = TryingBackend(failures + [(done("ok"), nil)])
    var runtime = AgentRuntime(backend: backend, tools: [])
    runtime.pause = { _ in }
    runtime.fallbackModel = "backup"
    let events = try await collect(runtime.run(profile, messages: [.user("Hi")]))
    #expect(backend.models.withLock { $0 } == Array(repeating: profile.model, count: Retry.attempts + 1) + ["backup"])
    #expect(events.contains(.restarted(.fallback(model: "backup"))))
    #expect(events.contains(.usageOf(model: "backup", TokenUsage(input: 10, output: 2))))
    var transcript = RunTranscript()
    events.forEach { transcript.apply($0) }
    #expect(transcript.text == "ok")
    let denied = TryingBackend([([], Flaky(isTransient: false)), (done("unexpected"), nil)])
    var other = AgentRuntime(backend: denied, tools: [])
    other.fallbackModel = "backup"
    await #expect(throws: Flaky.self) { _ = try await collect(other.run(profile, messages: [.user("Hi")])) }
    #expect(denied.asked == 1)
}
