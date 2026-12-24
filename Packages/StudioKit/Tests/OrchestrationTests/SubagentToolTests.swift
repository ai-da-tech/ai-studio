import AgentKit
import Foundation
import Synchronization
import Testing
@testable import Orchestration

/// A model that, given a job, calls `change` when the job asks for a change and `change` is offered, else `peek`;
/// then reports the tool's result. It notes the tools each request offered and how many ran at once.
private final class JobBackend: ModelBackend, Sendable {
    let offered = Mutex<[[String]]>([])
    /// The model each job's first request asked, by the job's words.
    let models = Mutex<[String: String]>([:])
    let running = Mutex(0)
    let mostAtOnce = Mutex(0)

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        AsyncThrowingStream { continuation in
            Task {
                let names = request.tools.map(\.name)
                offered.withLock { $0.append(names) }
                if let job = request.messages.first?.text { models.withLock { $0[job] = $0[job] ?? request.model } }
                let now = running.withLock { $0 += 1; return $0 }
                mostAtOnce.withLock { $0 = max($0, now) }
                try? await Task.sleep(for: .milliseconds(100))
                running.withLock { $0 -= 1 }
                let job = request.messages.first?.text ?? ""
                if let result = request.messages.last?.parts.compactMap({ part -> ToolResult? in if case .toolResult(_, let result) = part { result } else { nil } }).first {
                    continuation.yield(.finished(ModelTurn(parts: [.text("report: \(result.content)")], stopReason: .endTurn, usage: TokenUsage(input: 10, output: 2))))
                } else {
                    let tool = job.contains("change") && names.contains("change") ? "change" : "peek"
                    let call = ToolCall(id: "c1", name: tool, arguments: .object(["path": .string(job)]))
                    continuation.yield(.finished(ModelTurn(parts: [.toolCall(call)], stopReason: .toolUse, usage: TokenUsage(input: 5, output: 1))))
                }
                continuation.finish()
            }
        }
    }
}

private struct NamedTool: Tool {
    let spec: ToolSpec
    init(_ name: String, _ risk: ToolRisk) { spec = ToolSpec(name: name, description: name, risk: risk) }
    func call(_ arguments: JSONValue) async throws -> ToolResult {
        ToolResult("\(spec.name) \(arguments["path"]?.stringValue ?? "")")
    }
}

private struct Gate: PermissionGate {
    let allows: Bool
    func decide(_ call: ToolCall, spec: ToolSpec) async -> PermissionDecision { allows || spec.risk == .read ? .allow : .deny }
}

/// What a run reported: the steps' names and the tokens.
private final class Recorder: Sendable {
    let steps = Mutex<[String]>([])
    let tokens = Mutex(0)
}

@Suite struct SubagentToolTests {
    @Test func reasoningAndExplicitModelOverrideRoutineReads() {
        #expect(SubagentTool.Job(title: "List", prompt: "Read README", writes: false).runsFast)
        #expect(!SubagentTool.Job(title: "Code review", prompt: "Check changes", writes: false).runsFast)
        #expect(!SubagentTool.Job(title: "Debug", prompt: "Find the root cause", writes: false).runsFast)
        #expect(SubagentTool.Job(title: "Code review", prompt: "Check", writes: false, fast: true).runsFast)
        #expect(!SubagentTool.Job(title: "Edit", prompt: "Rename", writes: true).runsFast)
    }

    private func tool(_ backend: JobBackend, allows: Bool = true, recorder: Recorder = Recorder(), fast: String? = nil) -> SubagentTool {
        let profile = AgentProfile(id: "dev", displayName: "Dev", systemPrompt: "You code.", model: "m")
        var cheap = profile
        if let fast { cheap.model = fast }
        let setup = SubagentTool.Setup(
            backend: backend, profile: profile,
            tools: [NamedTool("peek", .read), NamedTool("change", .write), NamedTool("ask_agent", .read), NamedTool("run_subagents", .read)],
            gate: Gate(allows: allows), fast: fast == nil ? nil : cheap
        )
        return SubagentTool(setup, report: { event in
            if case .toolStarted(let call) = event { recorder.steps.withLock { $0.append(call.name) } }
        }, onUsage: { usage, _ in recorder.tokens.withLock { $0 += usage.input + usage.output } })
    }

    @Test func compactParentResultKeepsFullReportInProgress() async throws {
        let backend = JobBackend()
        let full = Mutex<String>("")
        let estimates = Mutex<RequestEstimate>(.init())
        var agent = SubagentTool(tool(backend).setup, progress: { event in
            if case .ended(_, _, let report) = event { full.withLock { $0 = report } }
        })
        agent.observeRequest = { value in estimates.withLock { $0.add(value, subagent: true) } }
        let prompt = String(repeating: "data ", count: 1_000) + "conclusion"
        let result = try await agent.call(.object(["jobs": .array([
            .object(["title": .string("Review"), "prompt": .string(prompt)])
        ])]))
        #expect(full.withLock { $0 } == "report: peek " + prompt)
        #expect(result.content.count < 3_120)
        #expect(result.content.hasSuffix("conclusion"))
        #expect(estimates.withLock { $0.delegated } > 0)
    }

    @Test func jobsRunSideBySideAndReportInOrder() async throws {
        let backend = JobBackend()
        let recorder = Recorder()
        let result = try await tool(backend, recorder: recorder).call(.object(["jobs": .array([
            .object(["title": .string("Tests"), "prompt": .string("look at tests")]),
            .object(["title": .string("Docs"), "prompt": .string("look at docs")]),
            .object(["title": .string("Fix"), "prompt": .string("change main.go"), "writes": .bool(true)]),
        ])]))
        #expect(result.content == "## Tests\nreport: peek look at tests\n\n## Docs\nreport: peek look at docs\n\n## Fix\nreport: change change main.go")
        #expect(!result.isError)
        #expect(backend.mostAtOnce.withLock { $0 } >= 2)
        #expect(Set(recorder.steps.withLock { $0 }) == ["↳ Tests · peek", "↳ Docs · peek", "↳ Fix · change"])
        #expect(recorder.tokens.withLock { $0 } == 3 * 18)
    }

    @Test func onlyAWritingJobGetsWritingToolsAndNoneGetsSubagents() async throws {
        let backend = JobBackend()
        _ = try await tool(backend).call(.object(["jobs": .array([.object(["title": .string("Look"), "prompt": .string("change nothing")])])]))
        _ = try await tool(backend).call(.object(["jobs": .array([.object(["title": .string("Edit"), "prompt": .string("change it"), "writes": .bool(true)])])]))
        let offered = backend.offered.withLock { $0 }
        #expect(offered.first == ["peek"])
        #expect(offered.last == ["peek", "change"])
    }

    @Test func theGateStillDecides() async throws {
        let result = try await tool(JobBackend(), allows: false).call(.object(["jobs": .array([
            .object(["title": .string("Edit"), "prompt": .string("change it"), "writes": .bool(true)]),
        ])]))
        #expect(result.content == "## Edit\nreport: The user declined this action.")
    }

    @Test func jobsAreChecked() throws {
        #expect(throws: (any Error).self) { try SubagentTool.jobs(in: .object(["jobs": .array([])])) }
        let five = JSONValue.array((1...5).map { .object(["prompt": .string("job \($0)")]) })
        #expect(throws: (any Error).self) { try SubagentTool.jobs(in: .object(["jobs": five])) }
        #expect(try SubagentTool.jobs(in: .object(["jobs": .array([.object(["prompt": .string("a short job")])])])) == [SubagentTool.Job(title: "a short job", prompt: "a short job", writes: false)])
    }

    @Test func readingJobsRunOnTheCheaperModelUnlessTheAgentSaysSo() async throws {
        let backend = JobBackend()
        let spent = Mutex<[String]>([])
        let setup = tool(backend, fast: "small")
        let counting = SubagentTool(setup.setup, onUsage: { _, model in spent.withLock { $0.append(model) } })
        #expect(counting.spec.description.contains("(small)"))
        _ = try await counting.call(.object(["jobs": .array([
            .object(["title": .string("Look"), "prompt": .string("look around")]),
            .object(["title": .string("Edit"), "prompt": .string("change it"), "writes": .bool(true)]),
            .object(["title": .string("Think"), "prompt": .string("weigh it"), "model": .string("same")]),
            .object(["title": .string("Rename"), "prompt": .string("change a name"), "writes": .bool(true), "model": .string("fast")]),
        ])]))
        #expect(backend.models.withLock { $0 } == ["look around": "small", "change it": "m", "weigh it": "m", "change a name": "small"])
        #expect(Set(spent.withLock { $0 }) == ["small", "m"])
        // Without a cheaper model set, every job runs on the agent's own.
        let plain = JobBackend()
        _ = try await tool(plain).call(.object(["jobs": .array([.object(["title": .string("Look"), "prompt": .string("look again")])])]))
        #expect(plain.models.withLock { $0 } == ["look again": "m"])
        #expect(!tool(plain).spec.description.contains("cheaper"))
    }

    @Test func aSubagentsCallsGoThroughTheUsersHooks() async throws {
        struct Block: ToolHooks {
            func before(_ call: ToolCall) async -> String? { call.name == "change" ? "Blocked by a hook." : nil }
            func after(_ call: ToolCall, result: ToolResult) async -> ToolResult { result }
        }
        let backend = JobBackend()
        var setup = tool(backend).setup
        setup.hooks = Block()
        let result = try await SubagentTool(setup).call(.object(["jobs": .array([
            .object(["title": .string("Fix"), "prompt": .string("change main.go"), "writes": .bool(true)]),
        ])]))
        #expect(result.content.contains("Blocked by a hook."))
    }

    @Test func aWritingJobIsAWriteForTheMode() {
        let subagents = tool(JobBackend())
        let reading: JSONValue = .object(["jobs": .array([.object(["prompt": .string("look")])])])
        let writing: JSONValue = .object(["jobs": .array([.object(["prompt": .string("change"), "writes": .bool(true)])])])
        #expect(subagents.spec(for: reading).risk == .read)
        #expect(subagents.spec(for: writing).risk == .write)
        #expect(AgentMode.plan.verdict(for: ToolCall(id: "1", name: subagents.spec.name, arguments: writing), spec: subagents.spec(for: writing)) != .allow)
    }
}
