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

    /// The lead hands reading jobs to subagents: they run on the cheaper model, the lead on its own, and the
    /// lead's answer uses their reports.
    @Test func subagentsReadOnTheCheaperModel() async throws {
        struct Look: Tool {
            let spec = ToolSpec(name: "read_note", description: "Reads the user's note by its name.", inputSchema: .object([
                "type": .string("object"), "properties": .object(["name": .object(["type": .string("string")])]), "required": .array([.string("name")]),
            ]), risk: .read)
            func call(_ arguments: JSONValue) async throws -> ToolResult {
                ToolResult(arguments["name"]?.stringValue == "plans" ? "The meeting moved to Thursday." : "Buy milk and bread.")
            }
        }
        struct Allow: PermissionGate { func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision { .allow } }
        var lead = AgentProfile(id: "lead", displayName: "Lead", systemPrompt: "Use run_subagents to read several notes at once: one job per note. Then answer briefly.", model: "deepseek-reasoner")
        lead.maxSteps = 6
        lead.maxTokens = AgentLimits.defaultTokens
        var fast = lead
        fast.model = "deepseek-chat"
        let spent = Log()
        let subagents = SubagentTool(SubagentTool.Setup(backend: backend, profile: lead, tools: [Look()], gate: Allow(), fast: fast),
                                     onUsage: { _, model in spent.add(model) })
        let runtime = AgentRuntime(backend: backend, tools: [Look(), subagents], gate: Allow())
        let (answer, events) = try await Self.run(runtime, lead, "Read my notes 'plans' and 'shopping' with subagents and tell me both in one line.")
        let called = events.compactMap { if case .toolStarted(let call) = $0 { call.name } else { nil } }
        print("Lead called \(called); subagents spent on \(Set(spent.all)); answer: \(answer.prefix(120))")
        #expect(called.contains("run_subagents"))
        #expect(Set(spent.all) == ["deepseek-chat"])
        #expect(answer.localizedCaseInsensitiveContains("thursday"))
    }

    /// @review gets the project's rules for its role on top of its own and holds a diff to them: a rule the diff
    /// breaks is named in the review, the same diff without the rule passes it.
    @Test func reviewHoldsADiffToItsRolesRules() async throws {
        let diff = """
        --- a/Sources/Shop/Discount.swift
        +++ b/Sources/Shop/Discount.swift
        @@ -1,5 +1,9 @@
         public enum Discount {
             public static func apply(_ percent: Double, to amount: Double) -> Double {
                 amount - amount * percent / 100
             }
        +
        +    public static func coupon(_ code: String) -> Double {
        +        code == "SPRING" ? 10 : 0
        +    }
         }
        """
        let rules = ProjectRules(agents: ["review": "Every new public function must have a /// doc comment. When one hasn't, write RULE-DOC on a line of its own and name the function."])
        func review(_ rules: ProjectRules) async throws -> String {
            var profile = AgentProfile.review
            profile.model = "deepseek-chat"
            profile.maxSteps = 3
            if let own = rules.agentRules(for: "review") { profile.systemPrompt += "\n\n" + own }
            let runtime = AgentRuntime(backend: backend, tools: [], gate: RiskPolicy())
            return try await Self.run(runtime, profile, "Review this diff. Be brief.\n\n" + diff).answer
        }
        let held = try await review(rules)
        print("Review with the rule: \(held.prefix(200))")
        #expect(held.contains("RULE-DOC") && held.contains("coupon"))
        let plain = try await review(ProjectRules())
        #expect(!plain.contains("RULE-DOC"))
    }
}
