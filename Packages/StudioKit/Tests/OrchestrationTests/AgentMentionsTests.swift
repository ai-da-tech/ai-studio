import AgentKit
import Foundation
import Orchestration
import Synchronization
import Testing

@Suite struct AgentMentionsTests {
    @Test func aMentionAtTheStartPicksTheAgent() {
        let agents = ["default", "dev", "review"]
        #expect(Mention.parse("@dev fix the build", agents: agents)! == ("dev", "fix the build"))
        #expect(Mention.parse("  @Review, look at this\nplease", agents: agents)! == ("review", "look at this\nplease"))
        #expect(Mention.parse("@dev", agents: agents)! == ("dev", ""))
        #expect(Mention.parse("@lead plan it", agents: agents) == nil)
        #expect(Mention.parse("ask @dev later", agents: agents) == nil)
        #expect(Mention.parse("email@dev.com", agents: agents) == nil)
    }

    @Test func askingAnAgentReturnsItsAnswer() async throws {
        let asked = Mutex<[String]>([])
        let tool = AskAgentTool(agents: [("review", "Reviews diffs"), ("dev", "")]) { agent, question in
            asked.withLock { $0.append("\(agent): \(question)") }
            if agent == "dev" { throw URLError(.timedOut) }
            return "Looks fine."
        }
        #expect(tool.spec.risk == .read)
        #expect(tool.spec.description.contains("@review — Reviews diffs; @dev"))
        let answer = try await tool.call(.object(["agent": .string("@review"), "question": .string("Check a.swift")]))
        #expect(answer.content == "@review answered:\nLooks fine." && !answer.isError)
        let failed = try await tool.call(.object(["agent": .string("dev"), "question": .string("Build it")]))
        #expect(failed.isError && failed.content.hasPrefix("@dev couldn't answer"))
        let unknown = try await tool.call(.object(["agent": .string("lead"), "question": .string("Plan")]))
        #expect(unknown.isError && unknown.content == "No agent @lead. Agents: @review, @dev.")
        #expect(asked.withLock { $0 } == ["review: Check a.swift", "dev: Build it"])
    }
}

@Test func aHandOffIsRecordedForTheEndOfTheTurn() async throws {
    let recorded = Mutex<[String]>([])
    let tool = HandOffTool(agents: ["review"]) { agent, note in recorded.withLock { $0.append("\(agent): \(note)") } }
    let result = try await tool.call(.object(["agent": .string("@review"), "note": .string("Check the diff")]))
    #expect(!result.isError && result.content.hasPrefix("@review takes over"))
    #expect(try await tool.call(.object(["agent": .string("dev"), "note": .string("x")])).isError)
    #expect(recorded.withLock { $0 } == ["review: Check the diff"])
}
