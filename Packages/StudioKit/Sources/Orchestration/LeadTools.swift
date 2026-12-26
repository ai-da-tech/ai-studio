import AgentKit
import Foundation
import Store

/// The tools `@lead` runs a goal with: it reads the goal's tasks, splits the goal into new ones, gives tasks to
/// the project's agents with a note, and closes them. Giving work starts the agent; its result comes back to
/// `@lead` as a report (see the app's task workspace).
public struct LeadTools: Sendable {
    /// Starts `agent` on a task with `note` as its instruction; returns an error to show the model, or nil.
    public typealias Dispatch = @Sendable (_ task: ProjectTask.ID, _ agent: String, _ note: String) async -> String?

    let goal: ProjectTask
    let handle: String
    let agents: [String]
    let store: TaskStore
    let dispatch: Dispatch
    let cascades: [String: String]
    let startCascade: (@Sendable (UUID, String, String, String) async -> String?)?

    var cascadeField: [(String, String, String)] {
        guard !cascades.isEmpty else { return [] }
        let choices = cascades.keys.sorted().map { $0 + " (@" + (cascades[$0] ?? "") + ")" }
        return [("cascade", "string", "Optional saved sequence for a new assignment. Match the first agent: " + choices.joined(separator: ", "))]
    }

    func selection(_ arguments: JSONValue, agent: String?) throws -> Dispatch {
        guard let name = arguments["cascade"]?.stringValue, !name.isEmpty else { return dispatch }
        guard let agent, cascades[name] == agent, let startCascade else { throw LeadFailure("Choose a matching cascade and agent.") }
        return { id, role, note in await startCascade(id, role, note, name) }
    }
    let refusal: @Sendable () async -> String?
    let deploymentReviewed: (@Sendable (UUID, String) async -> Void)?
    /// Sets a task's status: the app's own way, which stops an agent on a task put aside; the store's alone otherwise.
    let setStatus: @Sendable (_ task: ProjectTask.ID, _ status: TaskStatus) async throws -> Void

    /// - Parameters:
    ///   - goal: The task `@lead` was given; the tasks it creates belong to it.
    ///   - agents: Handles `@lead` may give work to.
    ///   - lead: The lead's own handle — `lead`, or a team's lead — which isn't one of them.
    ///   - deploymentReviewed: Recheck the goal after this lead turn finishes successfully.
    ///   - setStatus: How `set_status` sets one: by default in the store; the app stops the agent of a task put aside.
    public init(goal: ProjectTask, agents: [String], lead: String = "lead", store: TaskStore,
                deploymentReviewed: (@Sendable (UUID, String) async -> Void)? = nil,
                setStatus: (@Sendable (_ task: ProjectTask.ID, _ status: TaskStatus) async throws -> Void)? = nil,
                refusal: @escaping @Sendable () async -> String? = { nil },
                cascades: [String: String] = [:],
                startCascade: (@Sendable (UUID, String, String, String) async -> String?)? = nil,
                dispatch: @escaping Dispatch) {
        self.goal = goal
        self.handle = lead
        self.agents = agents.filter { $0 != lead }
        self.store = store
        self.deploymentReviewed = deploymentReviewed
        self.setStatus = setStatus ?? { [store] id, status in _ = try store.transition(status, of: id, origin: .lead) }
        self.refusal = refusal
        self.cascades = cascades
        self.startCascade = startCascade
        self.dispatch = dispatch
    }

    public var all: [any Tool] {
        [ListTasks(lead: self), CreateTask(lead: self), HandOff(lead: self), SetStatus(lead: self)]
    }

    /// The 8 characters of a task's id the model refers to it by.
    public static func shortID(_ id: UUID) -> String {
        String(id.uuidString.lowercased().prefix(8))
    }

    /// The goal's task named by `reference`: its short or full id, or its exact title.
    func task(_ reference: String) throws -> ProjectTask {
        let reference = reference.trimmingCharacters(in: .whitespaces).lowercased()
        let tasks = try store.subtasks(of: goal.id)
        let ids = tasks.filter { Self.shortID($0.id) == reference || $0.id.uuidString.lowercased() == reference }
        let matches = ids.isEmpty ? tasks.filter { $0.title.lowercased() == reference } : ids
        if matches.count == 1, let task = matches.first { return task }
        if matches.count > 1 { throw LeadFailure("Ambiguous task. Use its unique id from list_tasks.") }
        throw LeadFailure("No task \(reference) in this goal. Call list_tasks to see them.")
    }

    func checkAgent(_ agent: String) throws -> String {
        let handle = agent.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard agents.contains(handle) else {
            throw LeadFailure("No agent @\(handle) on this project. Agents: \(agents.map { "@" + $0 }.joined(separator: ", ")).")
        }
        return handle
    }

    /// A task in one line, as list_tasks shows it.
    public static func overview(_ tasks: [ProjectTask]) -> String {
        guard !tasks.isEmpty else { return "" }
        let open = tasks.filter { $0.status != .done }
        var lines = ["Subtasks: \(tasks.count - open.count) done, \(open.count) open. Use list_tasks for the full list."]
        for task in open.prefix(12) {
            let title = task.title.replacingOccurrences(of: "\n", with: " ")
            lines.append("\(shortID(task.id)) [\(task.status.rawValue)] @\(task.assignee ?? "unassigned") \(title.prefix(100))")
        }
        return lines.joined(separator: "\n")
    }

    static func line(_ task: ProjectTask) -> String {
        "\(shortID(task.id)) [\(task.status.rawValue)] \(task.title)" + (task.assignee.map { " — @\($0)" } ?? "")
    }
}

struct LeadFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func object(_ properties: [(String, String, String)], required: [String]) -> JSONValue {
    var fields: [String: JSONValue] = [:]
    for (name, type, description) in properties {
        fields[name] = .object(["type": .string(type), "description": .string(description)])
    }
    return .object(["type": .string("object"), "properties": .object(fields), "required": .array(required.map { .string($0) })])
}

private struct ListTasks: Tool {
    let lead: LeadTools
    let spec = ToolSpec(
        name: "list_tasks",
        description: "List the tasks of this goal: id, status, title and the agent each is with.",
        inputSchema: object([], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let tasks = try lead.store.subtasks(of: lead.goal.id)
        guard !tasks.isEmpty else { return ToolResult("No subtasks. Handle a single change here.") }
        return ToolResult(tasks.map(LeadTools.line).joined(separator: "\n"))
    }
}

private struct CreateTask: Tool {
    let lead: LeadTools
    var spec: ToolSpec {
        ToolSpec(
            name: "create_task",
            description: "Create only independent work. Never duplicate a running assignment or track your own steps. " + (lead.agents.isEmpty ? "No other agents are configured." : "Delegate by naming one of: \(lead.agents.map { "@" + $0 }.joined(separator: ", "))."),
            inputSchema: object([
                ("title", "string", "What should be done, in a few words."),
                ("details", "string", "What the agent needs to know: the change, where, how to check it."),
                ("agent", "string", "The agent to start on it now, such as dev. Leave out to keep it queued."),
            ] + lead.cascadeField, required: ["title"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let title = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw LeadFailure("Missing argument: title.")
        }
        let details = arguments["details"]?.stringValue ?? ""
        // Models often send an empty string for a field they leave out: that keeps the task queued too.
        let named = arguments["agent"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let agent = try named.flatMap { $0.isEmpty ? nil : $0 }.map(lead.checkAgent)
        if let reason = await lead.refusal() { throw LeadFailure(reason) }
        let dispatch = try lead.selection(arguments, agent: agent)
        let siblings = try lead.store.subtasks(of: lead.goal.id)
        guard !TaskExecution.duplicate(title, among: siblings) else {
            throw LeadFailure("Task already open. Use its existing result or wait for its report.")
        }
        if let agent, siblings.contains(where: { $0.assignee == agent && $0.status == .running }) {
            throw LeadFailure("This agent is already working on this goal. Wait for its report.")
        }
        var draft = ProjectTask(projectID: lead.goal.projectID, title: title, details: details, parentID: lead.goal.id)
        draft.createdByLead = lead.handle
        let task = try lead.store.add(draft)
        guard let agent else { return ToolResult("Created \(LeadTools.line(task)). If you do this yourself, call set_status with status done and a result describing the work and checks before your final reply.") }
        if let error = await dispatch(task.id, agent, details) { return ToolResult(error, isError: true) }
        return ToolResult("Created \(LeadTools.shortID(task.id)) and gave it to @\(agent). Its result comes back to you when it is done.")
    }
}

private struct HandOff: Tool {
    let lead: LeadTools
    var spec: ToolSpec {
        ToolSpec(
            name: "hand_off_task",
            description: "Give a task of this goal, with everything done on it, to an agent (\(lead.agents.map { "@" + $0 }.joined(separator: ", "))) with a note on what to do next — such as to @review after @dev, or back to @dev with what to fix.",
            inputSchema: object([
                ("task", "string", "The task's id from list_tasks."),
                ("agent", "string", "The agent to give it to, such as review."),
                ("note", "string", "What the agent should do next."),
            ] + lead.cascadeField, required: ["task", "agent", "note"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let task = try lead.task(arguments["task"]?.stringValue ?? "")
        let agent = try lead.checkAgent(arguments["agent"]?.stringValue ?? "")
        if let reason = await lead.refusal() { throw LeadFailure(reason) }
        let dispatch = try lead.selection(arguments, agent: agent)
        let note = arguments["note"]?.stringValue ?? ""
        if let error = await dispatch(task.id, agent, note) { return ToolResult(error, isError: true) }
        return ToolResult("Gave \(LeadTools.shortID(task.id)) to @\(agent). Its result comes back to you when it is done.")
    }
}

private struct SetStatus: Tool {
    let lead: LeadTools
    let spec = ToolSpec(
        name: "set_status",
        description: "Close only your own completed subtasks or delegated subtasks in review after checking their reports. Always include result for done. Use waiting for a user decision, queued to pause. The user closes the goal unless deployment is verified.",
        inputSchema: object([
            ("task", "string", "The task's id from list_tasks."),
            ("status", "string", "One of: queued, waiting, review, done."),
            ("result", "string", "What you completed or accepted and how you checked it, in the user's language."),
            ("deployment", "string", "Only on accepting a devops subtask that deployed the requested release: describe the target, version and independent verification of the entire goal. Omit for CI, builds, plans, errors or remaining work."),
        ], required: ["task", "status"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let task = try lead.task(arguments["task"]?.stringValue ?? "")
        guard let status = (arguments["status"]?.stringValue).flatMap(TaskStatus.init(rawValue:)), status != .running else {
            throw LeadFailure("The status must be one of: queued, waiting, review, done.")
        }
        let result = arguments["result"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verification = arguments["deployment"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !verification.isEmpty {
            guard status == .done, task.assignee == "devops", lead.goal.parentID == nil,
                  lead.deploymentReviewed != nil else { throw LeadFailure("Deployment verification requires a DevOps report on a root goal.") }
        }
        if status == .done {
            guard !result.isEmpty, try lead.store.recordLeadResult(result, for: task.id, goal: lead.goal.id, lead: lead.handle) else {
                throw LeadFailure("Provide a result for your own completed work or a delegated task in review with a successful report. Check open dependencies and subtasks.")
            }
            if !verification.isEmpty { await lead.deploymentReviewed?(task.id, verification) }
            return ToolResult("Recorded @\(lead.handle)'s result and closed \(LeadTools.shortID(task.id)).")
        }
        guard result.isEmpty else { throw LeadFailure("Use result only with done.") }
        let working = task.status == .running
        try await lead.setStatus(task.id, status)
        if status.putsAside, working {
            return ToolResult("\(LeadTools.shortID(task.id)) is now \(status.rawValue); its agent was stopped, and nothing it did is reported.")
        }
        return ToolResult("\(LeadTools.shortID(task.id)) is now \(status.rawValue).")
    }
}

extension ProjectTask {
    /// What `@lead` is told when an agent finishes one of the goal's tasks.
    public func report(agent: String, answer: String, error: String?) -> String {
        var text = "Report: @\(agent) finished task \(LeadTools.shortID(id)) “\(title)”."
        if let error { text += "\nIt failed: \(ContextBudget.report(error, limit: 1500))" }
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !answer.isEmpty { text += "\nIts answer:\n\(ContextBudget.report(answer, limit: 3000))" }
        text += "\nReview the report. If complete, call set_status with done and your verification in result. Otherwise hand it on or ask the user. Leave the goal waiting unless you verified a requested deployment by @devops."
        return text
    }
}
