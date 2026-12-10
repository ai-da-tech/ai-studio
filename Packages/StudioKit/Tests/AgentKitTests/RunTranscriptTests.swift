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
