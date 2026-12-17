import Foundation
import Testing
@testable import AgentKit

@Suite struct RunTranscriptTests {
    let start = Date(timeIntervalSinceReferenceDate: 0)

    @Test func toolStepsCarryTheirOutcomeAndDuration() {
        var transcript = RunTranscript()
        let read = ToolCall(id: "1", name: "read_file", arguments: .object(["path": .string("README.md")]))
        let shell = ToolCall(id: "2", name: "shell", arguments: .object(["command": .string("git log")]))
        transcript.apply(.toolStarted(read), at: start)
        #expect(transcript.steps.first?.state == .running)
        #expect(!transcript.isThinking)
        transcript.apply(.toolFinished(read, ToolResult("text")), at: start + 0.5)
        transcript.apply(.toolStarted(shell), at: start + 1)
        transcript.apply(.toolFinished(shell, ToolResult("boom", isError: true)), at: start + 3)

        #expect(transcript.steps.map(\.subject) == ["README.md", "git log"])
        #expect(transcript.steps.map(\.state) == [.done, .failed])
        #expect(transcript.steps.map(\.duration) == [0.5, 2])
        #expect(transcript.isThinking)
    }

    @Test func aDeniedCallBecomesADeniedStep() {
        var transcript = RunTranscript()
        let shell = ToolCall(id: "1", name: "shell", arguments: .object(["command": .string("rm -rf build")]))
        transcript.apply(.toolDenied(shell), at: start)
        #expect(transcript.steps.count == 1)
        #expect(transcript.steps.first?.state == .denied)
    }

    @Test func onlyTextAfterTheLastToolIsTheAnswer() {
        var transcript = RunTranscript()
        transcript.apply(.text("Let me look."))
        transcript.apply(.toolStarted(ToolCall(id: "1", name: "read_file")))
        transcript.apply(.text("It fails on line 57"))
        transcript.apply(.text("."))
        transcript.apply(.finished([]))
        #expect(transcript.text == "It fails on line 57.")
        #expect(!transcript.isThinking)
    }

    @Test func subjectFallsBackToAnyStringArgument() {
        #expect(RunTranscript.subject(of: .object(["b": .string("two"), "a": .string("one")])) == "one")
        #expect(RunTranscript.subject(of: .object(["count": .number(3)])) == "")
    }
}

@Test func aStepSaysWhatItDoesAndStopsWithTheTurn() {
    var transcript = RunTranscript()
    let call = ToolCall(id: "t1", name: "execute", arguments: .object(["name": .string("Terminal")]))
    transcript.apply(.toolStarted(call))
    transcript.describe("t1", as: "git status")
    #expect(transcript.steps.first?.subject == "git status")
    transcript.apply(.finished([]))
    #expect(transcript.steps.first?.state == .stopped)
}

@Test func aStepShowsItsCommandOutputAndChanges() {
    var transcript = RunTranscript()
    let shell = ToolCall(id: "s", name: "shell", arguments: .object(["command": .string("swift test\n  --filter X"), "timeout": .number(60)]))
    transcript.apply(.toolStarted(shell))
    #expect(transcript.steps[0].input == "swift test\n  --filter X")
    transcript.detail("s", output: "Building…")
    #expect(transcript.steps[0].output == "Building…")
    transcript.apply(.toolFinished(shell, ToolResult(String(repeating: "x", count: RunTranscript.outputLimit + 10) + "END")))
    #expect(transcript.steps[0].output.hasSuffix("END") && transcript.steps[0].output.count <= RunTranscript.outputLimit + 2)

    let edit = ToolCall(id: "e", name: "edit_file", arguments: .object([
        "path": .string("a.swift"), "old_text": .string("one\ntwo\nthree"), "new_text": .string("one\n2\nthree"),
    ]))
    transcript.apply(.toolStarted(edit))
    let change = transcript.steps[1].changes.first
    #expect(transcript.steps[1].input == nil)
    #expect(change?.lines.map(\.kind) == [.same, .removed, .added, .same])
    #expect(change.map { $0.lineCounts.added == 1 && $0.lineCounts.removed == 1 } == true)

    let grep = ToolCall(id: "g", name: "Grep", arguments: .object(["pattern": .string("TODO"), "path": .string("Sources")]))
    transcript.apply(.toolStarted(grep))
    #expect(transcript.steps[2].subject == "Sources")
    #expect(transcript.steps[2].input == "pattern: TODO")
}

@Test func thinkingSaysItsLatestLine() {
    var transcript = RunTranscript()
    transcript.think("Looking at the tests.\nThe build ")
    transcript.think("fails at line 3.")
    #expect(transcript.currentThought == "The build fails at line 3.")
    transcript.apply(.toolStarted(ToolCall(id: "1", name: "read_file", arguments: .object(["path": .string("a")]))))
    #expect(transcript.currentThought == nil)
}

@Test func thoughtsStayWhereTheyCame() {
    var transcript = RunTranscript()
    let start = Date(timeIntervalSince1970: 0)
    transcript.apply(.text(""), at: start)
    transcript.apply(.thinking("Where is the "), at: start.addingTimeInterval(1))
    transcript.apply(.thinking("config?"), at: start.addingTimeInterval(2))
    #expect(transcript.openThought?.text == "Where is the config?")
    transcript.apply(.text("Looking at it."), at: start.addingTimeInterval(5))
    let read = ToolCall(id: "1", name: "read_file", arguments: .object(["path": .string("config.yaml")]))
    transcript.apply(.toolStarted(read), at: start.addingTimeInterval(6))
    transcript.apply(.toolFinished(read, ToolResult("mongo: …")), at: start.addingTimeInterval(7))
    transcript.apply(.thinking("Mongo is local."), at: start.addingTimeInterval(9))
    transcript.apply(.text("It needs Mongo."), at: start.addingTimeInterval(10))
    transcript.apply(.finished([]), at: start.addingTimeInterval(11))

    #expect(transcript.thoughts.map(\.kind) == [.thinking, .note, .thinking])
    #expect(transcript.thoughts.map(\.afterSteps) == [0, 0, 1])
    // Timed from when the agent last did anything, when the thinking began.
    #expect(transcript.thoughts[0].duration == 5)
    #expect(transcript.thoughts[1].text == "Looking at it.")
    #expect(transcript.thoughts[2].duration == 3)
    #expect(transcript.text == "It needs Mongo.")
    #expect(transcript.openThought == nil)
}

@Test func outputLosesTheFenceAroundIt() {
    #expect(RunTranscript.unfenced("```console\n1\n2\n```") == "1\n2")
    #expect(RunTranscript.unfenced("plain") == "plain")
}

@Test func aRunningCommandShowsWhatItPrints() {
    var transcript = RunTranscript()
    let call = ToolCall(id: "s", name: "shell", arguments: .object(["command": .string("make")]))
    transcript.apply(.toolStarted(call))
    transcript.apply(.toolOutput(id: "s", text: "[1/3] cc a.c"))
    #expect(transcript.steps[0].output == "[1/3] cc a.c")
    transcript.apply(.toolFinished(call, ToolResult("done")))
    transcript.apply(.toolOutput(id: "s", text: "late"))
    #expect(transcript.steps[0].output == "done")
}

@Test func aPatchReadsAsItsLines() {
    let change = FileChange(path: "a", patch: "--- a\n+++ b\n@@ -1,2 +1,2 @@\n keep\n-old\n+new")
    #expect(change.lines.map(\.kind) == [.same, .removed, .added])
    #expect(change.lineCounts.added == 1 && change.lineCounts.removed == 1)
}

@Test func streamBatchesKeepToolBoundariesAndLatestSnapshots() {
    var transcript = RunTranscript()
    var batch = RunTranscript.StreamBatch()
    func send(_ event: AgentEvent) {
        if !batch.enqueue(event, for: transcript) {
            batch.apply(to: &transcript)
            batch = .init()
            transcript.apply(event)
        }
    }
    send(.thinking("checking "))
    send(.thinking("input"))
    send(.text("first"))
    send(.text(" note"))
    send(.toolPreparing(id: "one", name: "echo", inputSoFar: 1))
    #expect(transcript.steps.count == 1)
    #expect(transcript.thoughts.map(\.text) == ["checking input", "first note"])
    for n in 2...500 { send(.toolPreparing(id: "one", name: "echo", inputSoFar: n)) }
    #expect(transcript.steps.first?.inputSoFar == 1)
    send(.toolPreparing(id: "two", name: "other", inputSoFar: 10))
    #expect(transcript.steps.map(\.inputSoFar) == [500, 10])
    let call = ToolCall(id: "one", name: "echo", arguments: .object([:]))
    send(.toolStarted(call))
    send(.toolOutput(id: "one", text: "partial"))
    send(.toolOutput(id: "one", text: "full"))
    batch.apply(to: &transcript)
    #expect(transcript.steps.first?.output == "full")
}

@Test func bufferedThoughtsRespectLimitsAndClearRetryState() {
    var transcript = RunTranscript()
    transcript.apply(.restarted(.contextFull))
    var batch = RunTranscript.StreamBatch()
    let first = batch.enqueue(.thinking("start"), for: transcript)
    let rest = batch.enqueue(.thinking(String(repeating: "я", count: RunTranscript.thoughtLimit + 50)), for: transcript)
    #expect(first && rest)
    batch.apply(to: &transcript)
    #expect(transcript.restart == nil)
    #expect(transcript.openThought?.text.count == RunTranscript.thoughtLimit)
    #expect(transcript.currentThought == "…" + String(repeating: "я", count: 159))
    var direct = RunTranscript()
    direct.think("start")
    direct.think(String(repeating: "я", count: RunTranscript.thoughtLimit + 50))
    #expect(direct.openThought?.text == transcript.openThought?.text)
}

@Test func streamBatchesKeepThoughtsFollowingTextSeparate() {
    var transcript = RunTranscript()
    var batch = RunTranscript.StreamBatch()
    let text = batch.enqueue(.text("answer"), for: transcript)
    let thinking = batch.enqueue(.thinking("next"), for: transcript)
    #expect(text && !thinking)
    batch.apply(to: &transcript)
    transcript.apply(.thinking("first\n  newest line  \n  \n"))
    #expect(transcript.text == "answer")
    #expect(transcript.currentThought == "newest line")
    let exact = String(repeating: "🌻", count: RunTranscript.outputLimit)
    #expect(RunTranscript.tail(exact) == exact)
    #expect(RunTranscript.tail("a" + exact) == "…\n" + exact)
}
