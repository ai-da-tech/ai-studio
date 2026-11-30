import AgentKit
import Foundation
import Store
import Synchronization
import Testing
@testable import Orchestration
@testable import Providers

/// A team on a real model: the coordinator asks the reviewer and saves the verdict through the permission gate.
/// Runs only with `DEEPSEEK_API_KEY` in the environment.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"] != nil))
struct LiveTeamTests {
    private let backend = OpenAICompatibleBackend(server: .deepSeek, apiKey: ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"])

    /// What was recorded, from any task.
    private final class Log: Sendable {
        private let items = Mutex<[String]>([])
        func add(_ item: String) { items.withLock { $0.append(item) } }
        var all: [String] { items.withLock { $0 } }
    }

    /// Saves a note; changes something, so the gate is asked first.
    private struct SaveNote: Tool {
        let saved: Log
        var spec: ToolSpec {
            ToolSpec(
                name: "save_note", description: "Saves a short note for the user.",
                inputSchema: .object(["type": .string("object"), "properties": .object(["text": .object(["type": .string("string")])]), "required": .array([.string("text")])]),
                risk: .write
            )
        }
        func call(_ arguments: JSONValue) async throws -> ToolResult {
            saved.add(arguments["text"]?.stringValue ?? "")
            return ToolResult("Saved.")
        }
    }

    /// Runs a profile to the end and returns its text and the tokens it took.
    private static func run(_ runtime: AgentRuntime, _ profile: AgentProfile, _ text: String) async throws -> (answer: String, events: [AgentEvent]) {
        var answer = ""
        var events: [AgentEvent] = []
        for try await event in runtime.run(profile, messages: [.user(text)]) {
            events.append(event)
            if case .text(let fragment) = event { answer += fragment }
        }
        return (answer, events)
    }

    @Test func coordinatorAsksTheReviewerAndSavesThroughTheGate() async throws {
        let team = TeamTemplate.trio.agents.map { agent in
            var agent = agent
            agent.model = "deepseek-chat"
            return agent
        }
        let profiles = ProjectTeam.profiles(team)
        let coordinator = try #require(profiles.first)
        let reviewer = try #require(profiles.first { $0.id == "reviewer" })

        let asked = Log()
        let gated = Log()
        let backend = backend
        let ask = AskAgentTool(agents: [("planner", "plans"), ("reviewer", "reviews diffs")]) { handle, question in
            asked.add(handle)
            let member = profiles.first { $0.id == handle } ?? reviewer
            return try await Self.run(AgentRuntime(backend: backend, tools: []), member, question).answer
        }
        let save = SaveNote(saved: Log())
        let gate = RiskPolicy { call, _ in
            gated.add(call.name)
            return .allow
        }
        let runtime = AgentRuntime(backend: backend, tools: [ask, save], gate: gate)

        let task = """
        Have @reviewer review this diff, then save its verdict in one sentence with save_note.

        - func average(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(xs.count) }
        """
        let (_, events) = try await Self.run(runtime, coordinator, task)

        #expect(asked.all.contains("reviewer"))
        #expect(gated.all == ["save_note"], "ask_agent reads, so only the write goes through the gate")
        #expect(save.saved.all.count == 1)
        let tokens = events.reduce(0) { sum, event in if case .usage(let usage) = event { sum + usage.input + usage.output } else { sum } }
        #expect(tokens > 0)
        print("reviewer verdict:", save.saved.all)
    }
}
