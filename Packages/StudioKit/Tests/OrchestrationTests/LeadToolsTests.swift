import AgentKit
import Foundation
import Orchestration
import Store
import Testing

@Test func historyPrioritizesAcceptedReportsUntilReopened() async throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: URL(filePath: "/tmp/solutions-\(UUID())"))
    let goal = try db.tasks.add(ProjectTask(projectID: project.id, title: "Work", status: .running, assignee: "lead"))
    var child = ProjectTask(projectID: project.id, title: "Fix pagination", parentID: goal.id)
    child.createdByLead = "lead"
    try db.tasks.add(child)
    try db.tasks.add(ProjectTask(projectID: project.id, title: "Pagination"))
    #expect(try db.tasks.recordLeadResult("Keep the cursor. Tests pass.", for: child.id, goal: goal.id, lead: "lead"))
    let tool = TaskHistoryTool(store: db.tasks, task: goal)
    #expect(tool.spec.alwaysAsks)
    let query = JSONValue.object(["query": .string("pagination")])
    let result = try await tool.call(query)
    let rows = try JSONDecoder().decode([[String: String]].self, from: Data(result.content.utf8))
    #expect(rows.first?["acceptedReport"] == "Keep the cursor. Tests pass.")
    #expect(try db.tasks.acceptedReports(for: [child.id], projectID: UUID()).isEmpty)
    _ = try db.tasks.setStatus(.queued, of: child.id)
    let reopened = try await tool.call(query)
    #expect(!reopened.content.contains("acceptedReport"))
}

private actor Dispatches {
    var calls: [(ProjectTask.ID, String, String)] = []
    func add(_ call: (ProjectTask.ID, String, String)) { calls.append(call) }
}

private func setUp() throws -> (TaskStore, ProjectTask, Dispatches, [String: any Tool]) {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/lead-\(UUID().uuidString)"))
    let goal = try database.tasks.add(ProjectTask(projectID: project.id, title: "Ship task sources", assignee: "lead"))
    let dispatches = Dispatches()
    let tools = LeadTools(goal: goal, agents: ["default", "lead", "dev", "review"], store: database.tasks) { task, agent, note in
        await dispatches.add((task, agent, note))
        return nil
    }
    return (database.tasks, goal, dispatches, Dictionary(uniqueKeysWithValues: tools.all.map { ($0.spec.name, $0) }))
}

@Test func leadResultClosesOnlyItsOwnFinishedSubtaskAndKeepsTheReport() async throws {
    let (store, goal, _, tools) = try setUp()
    _ = try await tools["create_task"]!.call(.object(["title": .string("Editor")]))
    let task = try #require(try store.subtasks(of: goal.id).first)
    #expect(task.createdByLead == "lead")
    let result = "Обновил редактор. Проверил на временном файле."
    let args: JSONValue = .object(["task": .string(LeadTools.shortID(task.id)), "status": .string("done"), "result": .string(result)])
    _ = try await tools["set_status"]!.call(args)
    #expect(try store.task(task.id)?.status == .done)
    #expect(try store.task(task.id)?.assignee == "lead")
    #expect(try store.task(goal.id)?.status == goal.status)
    await #expect(throws: (any Error).self) { try await tools["set_status"]!.call(args) }
    let entries = try store.entries(of: task.id)
    #expect(entries.count == 2)
    #expect(entries.first?.kind == .turn(agentID: "lead", prompt: "", answer: result, steps: [], error: nil))
    #expect(entries.last?.kind == .status(.done))
}

@Test func leadResultRejectsManualDelegatedBlockedAndUnfinishedWork() async throws {
    let (store, goal, _, tools) = try setUp()
    let manual = try store.add(ProjectTask(projectID: goal.projectID, title: "Manual", parentID: goal.id))
    func finish(_ id: UUID, _ report: String = "Done") throws -> Bool {
        try store.recordLeadResult(report, for: id, goal: goal.id, lead: "lead")
    }
    #expect(try !finish(manual.id))
    _ = try await tools["create_task"]!.call(.object(["title": .string("Own")]))
    let task = try #require(try store.subtasks(of: goal.id).first { $0.title == "Own" })
    #expect(try !finish(task.id, "  "))
    try store.link(task.id, after: manual.id)
    #expect(try !finish(task.id))
    try store.setStatus(.done, of: manual.id)
    let child = try store.add(ProjectTask(projectID: goal.projectID, title: "Nested", parentID: task.id))
    #expect(try !finish(task.id))
    try store.setStatus(.done, of: child.id)
    try store.setStatus(.waiting, of: task.id)
    #expect(try !finish(task.id))
    try store.setStatus(.review, of: task.id)
    try store.handOff(task.id, to: "dev", note: "Check")
    #expect(try !finish(task.id))
    #expect(try store.task(task.id)?.assignee == "dev")
}

@Test func leadSplitsAGoalAndStartsAgents() async throws {
    let (store, goal, dispatches, tools) = try setUp()
    #expect(tools["create_task"]?.spec.risk == .write)
    #expect(tools["list_tasks"]?.spec.risk == .read)
    _ = try await tools["create_task"]!.call(.object(["title": .string("GitHub source"), "details": .string("List issues with a label"), "agent": .string("@dev")]))
    _ = try await tools["create_task"]!.call(.object(["title": .string("Settings UI")]))
    let tasks = try store.subtasks(of: goal.id)
    #expect(tasks.map(\.title) == ["GitHub source", "Settings UI"])
    #expect(tasks.allSatisfy { $0.parentID == goal.id })
    let calls = await dispatches.calls
    #expect(calls.count == 1)
    #expect(calls.first?.0 == tasks[0].id)
    #expect(calls.first?.1 == "dev")
    #expect(calls.first?.2 == "List issues with a label")
    let listed = try await tools["list_tasks"]!.call(.object([:])).content
    #expect(listed.contains("Settings UI"))
}

@Test func leadHandsOffAndClosesTasksByShortID() async throws {
    let (store, goal, dispatches, tools) = try setUp()
    _ = try await tools["create_task"]!.call(.object(["title": .string("GitHub source")]))
    let task = try #require(try store.subtasks(of: goal.id).first)
    let id = LeadTools.shortID(task.id)
    _ = try await tools["hand_off_task"]!.call(.object(["task": .string(id), "agent": .string("review"), "note": .string("Check it")]))
    #expect(await dispatches.calls.last?.1 == "review")
    try store.setStatus(.running, of: goal.id)
    try store.handOff(task.id, to: "review", note: "Check it")
    try store.setStatus(.running, of: task.id)
    try store.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "review", prompt: "", answer: "Tests passed", steps: [], error: nil)))
    #expect(try store.submitForReview(task.id, lead: "lead"))
    #expect(try store.task(task.id)?.status == .review)
    _ = try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("done"), "result": .string("Checked tests")]))
    #expect(try store.task(task.id)?.status == .done)
}

@Test func deploymentAcceptanceWaitsForTheLeadTurnToFinish() async throws {
    let (store, goal, dispatches, _) = try setUp()
    try store.setStatus(.running, of: goal.id)
    var child = ProjectTask(projectID: goal.projectID, title: "Deploy", status: .running, assignee: "devops", parentID: goal.id)
    child.createdByLead = "lead"
    let task = try store.add(child)
    let tools = LeadTools(goal: goal, agents: ["devops"], store: store, deploymentReviewed: { id, verification in
        await dispatches.add((id, "lead", verification))
    }) { _, _, _ in nil }
    let set = try #require(tools.all.first { $0.spec.name == "set_status" })
    let args: JSONValue = .object(["task": .string(LeadTools.shortID(task.id)), "status": .string("done"),
                                   "result": .string("Checked deployed version"), "deployment": .string("Production serves v1")])
    await #expect(throws: (any Error).self) { try await set.call(args) }
    #expect(await dispatches.calls.isEmpty)
    try store.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "devops", prompt: "", answer: "Deployed v1", steps: [], error: nil)))
    #expect(try store.submitForReview(task.id, lead: "lead"))
    _ = try await set.call(args)
    #expect(await dispatches.calls.first?.2 == "Production serves v1")
    #expect(try store.task(task.id)?.status == .done)
    #expect(try store.task(goal.id)?.status == .running)
}

@Test func completingAnInternalTaskRequiresAReport() async throws {
    let (store, goal, _, tools) = try setUp()
    _ = try await tools["create_task"]!.call(.object(["title": .string("GitHub source")]))
    let task = try #require(try store.subtasks(of: goal.id).first)
    let id = LeadTools.shortID(task.id)
    await #expect(throws: (any Error).self) { try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("done")])) }
    #expect(try store.task(task.id)?.status != .done)
    _ = try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("waiting")]))
    #expect(try store.task(task.id)?.status == .waiting)
}

@Test func leadIsToldWhatItCannotDo() async throws {
    let (_, _, _, tools) = try setUp()
    await #expect(throws: (any Error).self) { try await tools["hand_off_task"]!.call(.object(["task": .string("nope"), "agent": .string("dev"), "note": .string("")])) }
    await #expect(throws: (any Error).self) { try await tools["create_task"]!.call(.object(["title": .string("X"), "agent": .string("lead")])) }
    await #expect(throws: (any Error).self) { try await tools["create_task"]!.call(.object(["title": .string("X"), "agent": .string("ghost")])) }
}

@Test func anEmptyAgentLeavesTheTaskQueued() async throws {
    let (store, goal, dispatches, tools) = try setUp()
    _ = try await tools["create_task"]!.call(.object(["title": .string("A"), "agent": .string("")]))
    _ = try await tools["create_task"]!.call(.object(["title": .string("B"), "agent": .string(" @ ")]))
    #expect(try store.subtasks(of: goal.id).map(\.title) == ["A", "B"])
    #expect(await dispatches.calls.isEmpty)
}

@Test func incrementalReviewUsesSnapshotBeforeLastCompletedCheck() async throws {
    let id = UUID()
    func entry(_ kind: TaskEntry.Kind) -> TaskEntry { TaskEntry(taskID: id, kind: kind) }
    let history = [
        entry(.checkpoint(trees: ["repo": "start"])),
        entry(.checkpoint(trees: ["repo": "reviewed"])),
        entry(.turn(agentID: "review", prompt: "", answer: "Fix this", steps: ["task_diff"], error: nil)),
        entry(.checkpoint(trees: ["repo": "latest"])),
        entry(.turn(agentID: "review", prompt: "", answer: "Stopped", steps: ["task_diff"], error: "cancelled")),
        entry(.turn(agentID: "dev", prompt: "", answer: "Done", steps: ["task_diff"], error: nil)),
    ]
    #expect(TaskDiffTool.reviewBaseline(history, reviewer: "review") == ["repo": "reviewed"])
    #expect(TaskDiffTool.reviewBaseline(history, reviewer: "other") == nil)
    let tool = TaskDiffTool(changesSinceReview: { "delta" }) { "full" }
    let request = JSONValue.object(["since_review": .bool(true)])
    #expect(try await tool.call(request).content.hasSuffix("delta"))
    #expect(try await tool.call(.object([:])).content == "full")
    let fallback = TaskDiffTool(changesSinceReview: { nil }) { "full" }
    #expect(try await fallback.call(request).content.hasSuffix("full"))
    let unchanged = TaskDiffTool(changesSinceReview: { "" }) { "full" }
    #expect(try await unchanged.call(request).content.contains("No file changes"))
}

@Test func compactOverviewKeepsOpenWorkAndCountsFinishedTasks() {
    let project = UUID()
    let tasks = [ProjectTask(projectID: project, title: "Closed", status: .done),
                 ProjectTask(projectID: project, title: "Verify", status: .review, assignee: "review")]
    let text = LeadTools.overview(tasks)
    #expect(text.contains("1 done, 1 open"))
    #expect(text.contains("[review] @review Verify"))
    #expect(!text.contains("Closed"))
}

@Test func reportsSayWhoFinishedWhat() {
    let task = ProjectTask(projectID: UUID(), title: "GitHub source")
    let report = task.report(agent: "dev", answer: "Done, tests pass.", error: nil)
    #expect(report.contains("@dev finished task \(LeadTools.shortID(task.id))"))
    #expect(report.contains("Done, tests pass."))
}

@Test func aTeamsLeadGivesWorkToItsTeamNotToItself() async throws {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/lead-\(UUID().uuidString)"))
    let goal = try database.tasks.add(ProjectTask(projectID: project.id, title: "Ship it", assignee: "boss"))
    let tools = LeadTools(goal: goal, agents: ["boss", "planner", "reviewer"], lead: "boss", store: database.tasks) { _, _, _ in nil }
    let create = try #require(tools.all.first { $0.spec.name == "create_task" })
    _ = try await create.call(.object(["title": .string("Plan"), "agent": .string("planner")]))
    await #expect(throws: (any Error).self) { try await create.call(.object(["title": .string("X"), "agent": .string("boss")])) }
}

/// Done isn't set over work going on: a task its agent still works on, or one with a task under it at work or
/// waiting with questions (the user, 2026-12-16: a task went done while @devops' questions were open).
@Test func leadClosesNothingWithWorkOrQuestionsOpen() async throws {
    let (store, goal, _, tools) = try setUp()
    _ = try await tools["create_task"]!.call(.object(["title": .string("Deploy")]))
    let task = try #require(try store.subtasks(of: goal.id).first)
    let id = LeadTools.shortID(task.id)
    try store.setStatus(.running, of: task.id)
    await #expect(throws: (any Error).self) { try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("done")])) }
    #expect(try store.task(task.id)?.status == .running)
    try store.setStatus(.waiting, of: task.id)
    let middle = try store.add(ProjectTask(projectID: goal.projectID, title: "Infrastructure", parentID: task.id))
    let question = try store.add(ProjectTask(projectID: goal.projectID, title: "Which cluster?", status: .waiting, assignee: "devops", parentID: middle.id))
    await #expect(throws: (any Error).self) { try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("done")])) }
    try store.setStatus(.done, of: question.id)
    try store.setStatus(.review, of: task.id)
    #expect(try !store.recordLeadResult("Checked", for: task.id, goal: goal.id, lead: "lead"))
    try store.setStatus(.done, of: middle.id)
    _ = try await tools["set_status"]!.call(.object(["task": .string(id), "status": .string("done"), "result": .string("Checked")]))
    #expect(try store.task(task.id)?.status == .done)
}

private actor StatusChanges {
    var calls: [(ProjectTask.ID, TaskStatus)] = []
    func add(_ call: (ProjectTask.ID, TaskStatus)) { calls.append(call) }
}

/// A task put back in the queue goes through the app, which stops its agent at once (the user, 2026-12-17: @dev
/// finished a task @lead had put aside); the lead is told the agent was stopped.
@Test func puttingATaskAsideGoesThroughTheApp() async throws {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/lead-\(UUID().uuidString)"))
    let goal = try database.tasks.add(ProjectTask(projectID: project.id, title: "Sick leave states", assignee: "lead"))
    let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "States from 1C", assignee: "dev", parentID: goal.id))
    _ = try database.tasks.setStatus(.running, of: task.id)
    let changes = StatusChanges()
    let store = database.tasks
    let tools = Dictionary(uniqueKeysWithValues: LeadTools(goal: goal, agents: ["lead", "dev"], store: store, setStatus: { id, status in
        await changes.add((id, status))
        _ = try store.setStatus(status, of: id)
    }) { _, _, _ in nil }.all.map { ($0.spec.name, $0) })
    let answer = try await tools["set_status"]!.call(.object(["task": .string(LeadTools.shortID(task.id)), "status": .string("queued")])).content
    #expect(await changes.calls.map(\.1) == [.queued])
    #expect(await changes.calls.first?.0 == task.id)
    #expect(try store.task(task.id)?.status == .queued)
    #expect(answer.contains("stopped"))
}

@Test func onlyQueuedAndReviewPutATaskAside() {
    #expect(TaskStatus.allCases.filter(\.putsAside) == [.queued, .review])
}

@Test func soloTaskBlocksAssignmentBeforeCreatingAnOrphan() async throws {
    let (store, goal, _, _) = try setUp()
    let tools = LeadTools(goal: goal, agents: ["dev"], store: store, refusal: { TaskExecution.soloNote }) { _, _, _ in
        Issue.record("Unexpected dispatch")
        return nil
    }.all
    let create = try #require(tools.first { $0.spec.name == "create_task" })
    await #expect(throws: (any Error).self) {
        try await create.call(.object(["title": .string("IAM transaction"), "agent": .string("dev")]))
    }
    #expect(try store.subtasks(of: goal.id).isEmpty)
}

@Test func duplicateOpenTaskDoesNotStartANewWorker() async throws {
    let (store, goal, calls, tools) = try setUp()
    let create = try #require(tools["create_task"])
    _ = try await create.call(.object(["title": .string("Fix IAM"), "agent": .string("dev")]))
    await #expect(throws: (any Error).self) {
        try await create.call(.object(["title": .string(" fix   iam "), "agent": .string("dev")]))
    }
    #expect(try store.subtasks(of: goal.id).count == 1)
    #expect(await calls.calls.count == 1)
}

@Test func manualTaskDefaultsAndOptOutAreIsolated() throws {
    let id = UUID()
    let suite = "TaskExecutionTests." + id.uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    TaskExecution.initialize(id, defaults: defaults)
    #expect(defaults.bool(forKey: TaskExecution.soloKey(id)))
    defaults.set(false, forKey: TaskExecution.soloKey(id))
    TaskExecution.initialize(id, defaults: defaults)
    #expect(!defaults.bool(forKey: TaskExecution.soloKey(id)))
}

@Test func soloRequestAndSupersededIAMReports() {
    #expect(TaskExecution.requestsSolo("останови все и делай все сам - дофига токенов потрачена"))
    #expect(TaskExecution.requestsSolo("Делай сам!"))
    #expect(TaskExecution.requestsStopAll("Останови всех агентов!"))
    #expect(!TaskExecution.requestsStopAll("останови всех и делай сам"))
    #expect(!TaskExecution.requestsSolo("«делай сам» — это команда?"))
    #expect(!TaskExecution.requestsSolo("можно ли работать без агентов?"))
    #expect(!TaskExecution.requestsSolo("Report: делай сам"))
    var child = ProjectTask(projectID: UUID(), title: "IAM", assignee: "dev")
    child.status = .waiting
    var queue: [TaskReport] = []
    let first = TaskReport(child: child.id, agent: "dev", text: "First result")
    #expect(first.enqueue(in: &queue))
    #expect(!first.enqueue(in: &queue))
    #expect(first.isCurrent(child))
    child.assignee = "review"
    #expect(!first.isCurrent(child))
    let review = TaskReport(child: child.id, agent: "review", text: "Checked")
    #expect(!review.enqueue(in: &queue))
    #expect(queue.map(\.text) == ["Checked"])
    child.status = .running
    #expect(!review.isCurrent(child))
    child.status = .done
    #expect(!review.isCurrent(child))
}

@Test func submittedReportSurvivesReviewAndQueueRestore() throws {
    var child = ProjectTask(projectID: UUID(), title: "API", assignee: "dev")
    child.status = .review
    let ordinary = TaskReport(child: child.id, agent: "dev", text: "Result")
    #expect(!ordinary.isCurrent(child))
    let report = TaskReport(child: child.id, agent: "dev", text: "Result", submittedForReview: true)
    let restored = try JSONDecoder().decode(TaskReport.self, from: JSONEncoder().encode(report))
    #expect(restored.isCurrent(child))
    child.assignee = "review"
    #expect(!restored.isCurrent(child))
    let checked = TaskReport(child: child.id, agent: "review", text: "Checked", submittedForReview: true)
    #expect(checked.isCurrent(child))
    child.status = .queued
    #expect(!checked.isCurrent(child))
}

@Test func restoredWorkWaitsForExplicitResumeAndKeepsSeparateMessages() throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: URL(filePath: "/tmp/queue-\(UUID())"))
    let task = try db.tasks.add(ProjectTask(projectID: project.id, title: "Work"))
    let queue = TaskQueue(messages: [.init(text: "first", files: [URL(filePath: "/tmp/one")]),
                                     .init(text: "second", files: [], automation: true)],
                          reports: [.init(child: UUID(), agent: "dev", text: "ready")])
    try queue.save(for: task.id, in: db.tasks)
    try db.tasks.stagePrompt("running", for: task.id)
    try db.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "running", answer: "OK", steps: [], error: nil)))
    let restored = try TaskQueue.restore(for: task.id, in: db.tasks)
    #expect(restored.paused)
    #expect(restored.messages == queue.messages)
    #expect(restored.reports == queue.reports)
    try TaskQueue(paused: true).save(for: task.id, in: db.tasks)
    #expect(try TaskQueue.restore(for: task.id, in: db.tasks).paused)
    try TaskQueue().save(for: task.id, in: db.tasks)
    #expect(try db.tasks.queuedWork(for: task.id) == nil)
}

@Test func repeatedAssignmentsStopOnlyWhenTheSequenceRepeats() {
    var history = TaskRepetition()
    for i in 0..<100 {
        let next = TaskRepetition.transfer(to: "dev", note: "Fix \(i)")
        #expect(!history.repeats(next))
        history.record(next)
    }
    for item in ["dev", "review", "dev", "review", "dev"] {
        #expect(!history.repeats(item))
        history.record(item)
    }
    #expect(history.repeats("review"))
    #expect(!history.repeats("new evidence"))
    #expect(TaskRepetition.transfer(to: "dev", note: "a  b") == TaskRepetition.transfer(to: "dev", note: "a\nb"))
}

@Test func reconnectOnlyForTransientStartupErrorsAndHoldUnfinishedTurns() {
    #expect(TurnRecovery.retryStartup(URLError(.networkConnectionLost)))
    #expect(!TurnRecovery.retryStartup(URLError(.userAuthenticationRequired)))
    #expect(!TurnRecovery.retryStartup(CancellationError()))
    for reason in [nil, "error", "ended", "cancelled", "max_tokens"] {
        #expect(TurnRecovery.interrupted(reason))
    }
    #expect(!TurnRecovery.interrupted("end_turn"))
}

@Test func queueMovesAndEditsKeepIdentityAndFiles() {
    var items = ["a","b","c"].map { TaskQueue.Message(text: $0, files: [URL(filePath: "/tmp/" + $0)]) }
    let b = items[1]
    TaskQueue.move(b.id, to: .first, in: &items)
    items[0].text = "edited"
    #expect(items[0].files == b.files)
    TaskQueue.move(b.id, to: .last, in: &items)
    TaskQueue.move(b.id, to: .up, in: &items)
    #expect(items.map(\.text) == ["a","edited","c"])
    TaskQueue.move(b.id, to: .down, in: &items)
    #expect(items.last?.id == b.id)
}

@Test func taskJournalSurvivesReopeningAndTracksConflicts() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "studio.sqlite")
    let db = try StudioDatabase(url: file)
    let project = try db.projects.addLocal(folder: dir)
    let task = try db.tasks.add(ProjectTask(projectID: project.id, title: "Work"))
    var journal = TaskJournal(id: UUID(), taskID: task.id, agent: "dev")
    journal.steps.append(.init(tool: "edit_file", succeeded: true, files: ["a"]))
    try db.tasks.saveJournal(journal)
    let queue = TaskQueue(messages: [.init(text: "next", files: [])])
    try queue.save(for: task.id, in: db.tasks)
    let reopened = try StudioDatabase(url: file)
    #expect(try reopened.tasks.journals(for: task.id) == [journal])
    #expect(try TaskQueue.restore(for: task.id, in: reopened.tasks).paused)
    var other = TaskJournal(id: UUID(), taskID: UUID(), agent: "review")
    other.steps = journal.steps
    #expect(journal.conflicts(with: other) == ["a"])
    journal.outcome = .answered
    try reopened.tasks.saveJournal(journal)
    #expect(try db.tasks.journals(for: task.id) == [journal])
}

@Test func prioritiesSurviveRoundTripAndRespectManualOrdering() throws {
    var items = ["a","b","c","d"].map { TaskQueue.Message(text: $0, files: []) }
    let ids = items.map(\.id)
    TaskQueue.setPriority(true, for: ids[2], in: &items)
    TaskQueue.setPriority(true, for: ids[3], in: &items)
    TaskQueue.move(ids[1], to: .first, in: &items)
    TaskQueue.move(ids[2], to: .last, in: &items)
    #expect(items.map(\.text) == ["d","c","b","a"])
    let restored = try JSONDecoder().decode(TaskQueue.self, from: JSONEncoder().encode(TaskQueue(messages: items)))
    #expect(restored.messages.map(\.isPriority) == [true,true,false,false])
    TaskQueue.setPriority(false, for: ids[3], in: &items)
    #expect(items.map(\.text) == ["c","d","b","a"])
}

@Test func journalChecksApplyOnlyToLatestEdit() {
    var journal = TaskJournal(id: UUID(), taskID: UUID(), agent: "dev")
    let edit = TaskJournal.Step(tool: "edit_file", succeeded: true, files: ["a"])
    let build = TaskJournal.Step(tool: "shell", succeeded: true, files: [], subject: "swift build")
    journal.steps = [build, edit, .init(tool: "shell", succeeded: false, files: [], subject: "xcodebuild test")]
    #expect(journal.verification?.build == .missing)
    #expect(journal.verification?.tests == .failed)
    journal.steps += [build, .init(tool: "run_tests", succeeded: true, files: [])]
    #expect(journal.verification?.build == .passed)
    #expect(journal.verification?.tests == .passed)
    journal.steps.append(edit)
    #expect(journal.verification?.tests == .missing)
}

@Test func prolongedInspectionRequiresTimeAndResetsAfterWork() {
    var tracker = TaskInspection()
    let start = Date.now
    for _ in 0..<12 {
        let early = tracker.record(tool: "read_file", at: start)
        #expect(!early)
    }
    let prolonged = tracker.record(tool: "find_symbol", at: start.addingTimeInterval(181))
    let changed = tracker.record(tool: "edit_file", at: start.addingTimeInterval(182))
    let restarted = tracker.record(tool: "read_file", at: start.addingTimeInterval(500))
    #expect(prolonged)
    #expect(!changed)
    #expect(!restarted)
}

@Test func parallelTasksCompareActualCheckoutsAcrossProjectRoots() {
    let roots = ["/one", "/two"]
    let copy = ["/one": "/work/a", "/two": "/work/b"]
    #expect(TaskJournal.sharesCheckout(roots: roots, first: [:], second: [:]))
    #expect(TaskJournal.sharesCheckout(roots: roots, first: ["/one": "/work/a"], second: [:]))
    #expect(!TaskJournal.sharesCheckout(roots: roots, first: copy, second: [:]))
    #expect(TaskJournal.sharesCheckout(roots: roots, first: copy, second: copy))
}

@Test func irregularReadLoopsRequireRepeatedResults() {
    var tracker = TaskInspection()
    let start = Date.now
    var flagged = false
    for (i, key) in ["a","b","a","c","b","a","a","b"].enumerated() {
        flagged = tracker.record(tool: "read_file", observation: key, at: start.addingTimeInterval(Double(i * 10)))
    }
    #expect(flagged)
    let reset = tracker.record(tool: "write_file", at: start.addingTimeInterval(80))
    #expect(!reset)
}

@Test func automaticCheckMemoryIsScopedDeduplicatedAndRedacted() throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: FileManager.default.temporaryDirectory)
    var journal = TaskJournal(id: UUID(), taskID: UUID(), agent: "dev")
    let check = TaskJournal.Step(tool: "shell", succeeded: true, files: [], subject: "swift test --filter PrivateCase")
    let edit = TaskJournal.Step(tool: "write_file", succeeded: true, files: ["secret"])
    journal.steps = [.init(tool: "shell", succeeded: false, files: [], subject: "swift test"), edit, check]
    #expect(try !db.memory.learnChecks(from: journal, projectID: project.id))
    journal.outcome = .answered
    #expect(try db.memory.learnChecks(from: journal, projectID: project.id))
    #expect(try !db.memory.learnChecks(from: journal, projectID: project.id))
    #expect(try db.memory.notes(for: nil).isEmpty)
    #expect(try db.memory.notes(for: project.id).map(\.text) == ["Previously failed and later passed in this project: swift test"])
    journal.steps += [edit, .init(tool: "read_file", succeeded: true, files: [], subject: "swift build")]
    #expect(try !db.memory.learnChecks(from: journal, projectID: project.id))
}

@Test func leadChoosesOnlyMatchingCascadeBeforeCreatingTask() async throws {
    let (store, goal, calls, _) = try setUp()
    let tools = LeadTools(goal: goal, agents: ["dev", "review"], store: store,
                          cascades: ["Build": "dev"], startCascade: { id, role, _, name in
        await calls.add((id, role, name))
        return nil
    }) { _, _, _ in "Unexpected direct handoff" }
    let create = try #require(tools.all.first { $0.spec.name == "create_task" })
    do {
        _ = try await create.call(.object(["title": .string("UI"), "agent": .string("review"), "cascade": .string("Build")]))
        Issue.record("Accepted a mismatched first role")
    } catch {
        #expect(try store.subtasks(of: goal.id).isEmpty)
    }
    let result = try await create.call(.object(["title": .string("UI"), "agent": .string("dev"), "cascade": .string("Build")]))
    #expect(!result.isError)
    let selected = await calls.calls
    #expect(selected.count == 1 && selected.first?.2 == "Build")
}
