import AgentKit
import Foundation
import Store

/// Subagents for any agent on any model: hands self-contained jobs to fresh runs of the same agent — a clean
/// context each, the agent's own tools, the same permission gate — side by side, and gives back only their final
/// reports, so the agent's own context stays small. A subagent reads only, unless its job says it changes files;
/// it can't start subagents of its own. As Claude Code's Explore runs on Haiku, a job that only reads runs on the
/// cheaper model set for subagents, when there is one; a writing job on the agent's own. The agent may choose
/// otherwise for a job.
public struct SubagentTool: Tool {
    /// What a subagent is doing, for a map of the agents at work: it started, took a step, spent tokens, ended.
    public enum Progress: Sendable, Equatable {
        case started(id: UUID, title: String, prompt: String, model: String, writes: Bool)
        case step(id: UUID, String)
        case spent(id: UUID, TokenUsage)
        case ended(id: UUID, failed: Bool, report: String)
    }

    public struct Job: Sendable, Equatable {
        public let title: String
        public let prompt: String
        public let writes: Bool
        /// The agent's choice: true the cheaper model, false its own; nil leaves it to whether the job writes.
        public var fast: Bool? = nil

        /// Whether it runs on the cheaper model.
        var runsFast: Bool { fast ?? (!writes && !AgentEngine.needsReasoning(title: title, details: prompt)) }
    }

    /// How a subagent runs: the model behind the agent, its profile, its tools and its gate.
    public struct Setup: Sendable {
        public var backend: any ModelBackend
        public var profile: AgentProfile
        public var tools: [any Tool]
        public var gate: any PermissionGate
        /// The agent's profile on the cheaper model, at the same provider; nil runs every job on the agent's own.
        public var fast: AgentProfile?
        /// The user's hooks, as the agent's own calls go through them: a subagent's calls are no exception.
        public var hooks: (any ToolHooks)?

        public init(backend: any ModelBackend, profile: AgentProfile, tools: [any Tool], gate: any PermissionGate, fast: AgentProfile? = nil,
                    hooks: (any ToolHooks)? = nil) {
            self.backend = backend
            self.profile = profile
            self.tools = tools
            self.gate = gate
            self.fast = fast
            self.hooks = hooks
        }
    }

    /// `UserDefaults` key: how many subagents an agent may run at once, set on Agents → Providers.
    public static let limitKey = "Subagents.limit"
    public static let defaultLimit = 4
    public static let limitRange = 1...8
    /// At most this many jobs in one call, which all run at the same time.
    public static var limit: Int {
        let chosen = UserDefaults.standard.object(forKey: limitKey) as? Int ?? defaultLimit
        return min(max(chosen, limitRange.lowerBound), limitRange.upperBound)
    }
    /// Tools a subagent never gets: no subagents of its own, no talking to the team.
    /// Nor passing work to another project, nor changing the agent's memory: those are the agent's to decide.
    static let held: Set<String> = ["run_subagents", "ask_agent", "hand_off", "hand_off_task", "create_task", "set_status", "present_plan",
                                    "pass_to_project", "remember", "forget"]

    let setup: Setup
    /// A subagent's steps, for the parent's transcript: each tool call named after its job.
    let report: @Sendable (AgentEvent) -> Void
    /// Tokens spent, with the model that spent them.
    let onUsage: @Sendable (TokenUsage, _ model: String) -> Void
    let progress: @Sendable (Progress) -> Void
    public var beforeStep: (@Sendable () async throws -> Void)?
    public var accountUsage: (@Sendable (TokenUsage, String) async -> Void)?
    public var observeRequest: (@Sendable (RequestEstimate) async -> Void)?

    public init(_ setup: Setup, report: @escaping @Sendable (AgentEvent) -> Void = { _ in },
                onUsage: @escaping @Sendable (TokenUsage, _ model: String) -> Void = { _, _ in },
                progress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.setup = setup
        self.report = report
        self.onUsage = onUsage
        self.progress = progress
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: "run_subagents",
            description: "Run up to \(Self.limit) independent jobs in parallel. Each sees only its prompt and tools. Specify context and expected findings. Only final reports return. Avoid delegation for one quick step. Set writes for edits and assign separate files.\(setup.fast.map { " Routine reads use a cheaper model (\($0.model)). Reviews, complex investigations and writes default to yours." } ?? "")",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "jobs": .object([
                        "type": .string("array"),
                        "maxItems": .number(Double(Self.limit)),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "title": .object(["type": .string("string"), "description": .string("A few words naming the job, shown to the user.")]),
                                "prompt": .object(["type": .string("string"), "description": .string("The whole job: what to do, where, and what to report.")]),
                                "writes": .object(["type": .string("boolean"), "description": .string("It changes files or runs commands that do; false by default.")]),
                                "model": .object(["type": .string("string"), "enum": .array([.string("fast"), .string("same")]),
                                                  "description": .string("fast: cheaper model. same: yours. Default: fast for routine reads, same for investigations, reviews and writes.")]),
                            ]),
                            "required": .array([.string("title"), .string("prompt")]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("jobs")]),
            ]),
            risk: .read
        )
    }

    static func jobs(in arguments: JSONValue) throws -> [Job] {
        let jobs = (arguments["jobs"]?.arrayValue ?? []).compactMap { item -> Job? in
            guard let prompt = item["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else { return nil }
            let title = item["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let model = item["model"]?.stringValue
            return Job(title: title.isEmpty ? String(prompt.prefix(40)) : title, prompt: prompt, writes: item["writes"] == .bool(true),
                       fast: model == "fast" ? true : model == "same" ? false : nil)
        }
        guard !jobs.isEmpty else { throw SubagentFailure("Give at least one job with a prompt.") }
        guard jobs.count <= limit else { throw SubagentFailure("At most \(limit) jobs at a time; give the rest after these report.") }
        return jobs
    }

    /// A call with a job that writes changes things, and the mode judges it so: refused in Plan, asked in Manual.
    public func spec(for arguments: JSONValue) -> ToolSpec {
        runsAlone(arguments) ? spec.with(risk: .write) : spec
    }

    /// Jobs that write change files: such a call doesn't run beside another.
    public func runsAlone(_ arguments: JSONValue) -> Bool {
        (arguments["jobs"]?.arrayValue ?? []).contains { $0["writes"] == .bool(true) }
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let jobs = try Self.jobs(in: arguments)
        let reports = await withTaskGroup(of: (Int, String, Bool).self) { group in
            for (index, job) in jobs.enumerated() {
                group.addTask { await run(job, number: index + 1) }
            }
            var reports = Array(repeating: ("", false), count: jobs.count)
            for await (index, text, failed) in group { reports[index - 1] = (text, failed) }
            return reports
        }
        let limit = min(3_000, 12_000 / max(1, jobs.count))
        let text = zip(jobs, reports).map { job, report in
            "## \(job.title)\(report.1 ? " (failed)" : "")\n\(ContextBudget.report(report.0, limit: limit))"
        }.joined(separator: "\n\n")
        return ToolResult(text, isError: reports.allSatisfy(\.1))
    }

    /// One subagent to the end: its final words, or why it stopped.
    private func run(_ job: Job, number: Int) async -> (Int, String, Bool) {
        let id = UUID()
        let model = (job.runsFast ? setup.fast ?? setup.profile : setup.profile).model
        progress(.started(id: id, title: job.title, prompt: job.prompt, model: model, writes: job.writes))
        let (number, report, failed) = await work(job, number: number, id: id)
        progress(.ended(id: id, failed: failed, report: report))
        return (number, report, failed)
    }

    private func work(_ job: Job, number: Int, id: UUID) async -> (Int, String, Bool) {
        let tools = setup.tools.filter { !Self.held.contains($0.spec.name) && (job.writes || $0.spec.risk == .read) }
        var profile = job.runsFast ? setup.fast ?? setup.profile : setup.profile
        profile.systemPrompt += """


        You are a subagent: another agent gave you one job and gets only your final message. Do the job with your \
        tools. Report findings or changes, paths and lines, checks and unresolved issues in under 1,500 characters. \
        Omit raw logs and file dumps. \
        \(job.writes ? "You may change files for this job; keep to what it asks." : "Only read: don't change anything.")
        """
        var runtime = AgentRuntime(backend: setup.backend, tools: tools, gate: setup.gate, hooks: setup.hooks)
        runtime.beforeStep = beforeStep
        runtime.accountUsage = accountUsage
        runtime.observeRequest = observeRequest
        if !job.writes, job.fast == nil, profile.model != setup.profile.model {
            runtime.fallbackModel = setup.profile.model
        }
        var finished = false
        var answer = ""
        var paused: Int?
        do {
            for try await event in runtime.run(profile, messages: [.user(job.prompt)]) {
                switch event {
                case .toolStarted(let call):
                    report(.toolStarted(Self.named(call, job, number)))
                    progress(.step(id: id, Self.step(call)))
                case .toolFinished(let call, let result): report(.toolFinished(Self.named(call, job, number), result))
                case .toolDenied(let call): report(.toolDenied(Self.named(call, job, number)))
                case .toolOutput(let id, let text): report(.toolOutput(id: "sub\(number)-\(id)", text: text))
                case .usage(let usage):
                    onUsage(usage, profile.model)
                    progress(.spent(id: id, usage))
                case .finished(let all):
                    finished = true
                    // Paused at its step limit, the last message is AI Studio's note: the report is what came before.
                    let own = paused == nil ? all : Array(all.dropLast())
                    answer = own.last(where: { $0.role == .assistant && !$0.text.isEmpty })?.text ?? ""
                    if let paused { answer = "Stopped at its limit of \(paused) steps before finishing. What it had so far:\n\n" + answer }
                case .stepLimitReached(let steps): paused = steps
                case .usageOf(let model, let usage):
                    onUsage(usage, model)
                    progress(.spent(id: id, usage))
                case .text, .thinking, .refused, .compacted, .restarted, .toolPreparing: break
                }
            }
        } catch is CancellationError {
            return (number, "Stopped.", true)
        } catch {
            return (number, "Stopped: \(error.localizedDescription)" + (answer.isEmpty ? "" : "\n\n" + answer), true)
        }
        // A stream stopped by cancelling ends without throwing: the job was stopped, not done.
        if Task.isCancelled || !finished { return (number, "Stopped." + (answer.isEmpty ? "" : "\n\n" + answer), true) }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return (number, trimmed.isEmpty ? "No report." : trimmed, false)
    }

    /// A step as the map lists it: the tool and what it was given in short — a path, a pattern, a command.
    public static func step(_ call: ToolCall) -> String {
        let keys = ["path", "pattern", "command", "query", "url", "name", "file"]
        let detail = keys.lazy.compactMap { call.arguments[$0]?.stringValue }.first
        guard let detail, !detail.isEmpty else { return call.name }
        return call.name + " " + String(detail.prefix(80))
    }

    /// A subagent's call as the parent's transcript shows it: under its job, with an id of its own.
    static func named(_ call: ToolCall, _ job: Job, _ number: Int) -> ToolCall {
        ToolCall(id: "sub\(number)-\(call.id)", name: "↳ \(job.title) · \(call.name)", arguments: call.arguments)
    }
}

struct SubagentFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
