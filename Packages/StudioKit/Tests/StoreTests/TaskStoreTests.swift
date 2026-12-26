import Foundation
import Store
import Testing

private func project(in database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/tasks-\(UUID().uuidString)"))
}

@Test func onlyIdleCompletedTasksReleaseTheirAgent() {
    for status in TaskStatus.allCases {
        #expect(status.canReleaseAgent(busy: false, hasQueuedMessages: false) == (status == .done))
        #expect(!status.canReleaseAgent(busy: true, hasQueuedMessages: false))
        #expect(!status.canReleaseAgent(busy: false, hasQueuedMessages: true))
    }
}

@Test func tasksAreListedNewestFirstPerProject() throws {
    let database = try StudioDatabase()
    let a = try project(in: database)
    let b = try project(in: database)
    let first = try database.tasks.add(ProjectTask(projectID: a.id, title: "First", createdAt: .now.addingTimeInterval(-60)))
    let second = try database.tasks.add(ProjectTask(projectID: a.id, title: "Second"))
    try database.tasks.add(ProjectTask(projectID: b.id, title: "Elsewhere"))
    #expect(try database.tasks.tasks(in: a.id).map(\.id) == [second.id, first.id])
}

@Test func handOffAndStatusAreRecorded() throws {
    let database = try StudioDatabase()
    let task = try database.tasks.add(ProjectTask(projectID: try project(in: database).id, title: "Fix cancel"))
    try database.tasks.handOff(task.id, to: "dev", note: "")
    try database.tasks.setStatus(.running, of: task.id)
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Fix it", answer: "Done", steps: ["edit_file a.swift"], error: nil)))
    try database.tasks.setStatus(.running, of: task.id)
    try database.tasks.handOff(task.id, to: "review", note: "Check the diff")
    let stored = try #require(try database.tasks.tasks(in: task.projectID).first)
    #expect(stored.assignee == "review")
    #expect(stored.status == .running)
    #expect(try database.tasks.entries(of: task.id).map(\.kind) == [
        .handOff(from: nil, to: "dev", note: ""),
        .status(.running),
        .turn(agentID: "dev", prompt: "Fix it", answer: "Done", steps: ["edit_file a.swift"], error: nil),
        .handOff(from: "dev", to: "review", note: "Check the diff"),
    ])
}

@Test func removingAProjectRemovesItsTasksAndHistory() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let task = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Gone"))
    try database.tasks.handOff(task.id, to: "dev", note: "")
    try database.projects.remove(owner.id)
    #expect(try database.tasks.tasks(in: owner.id).isEmpty)
    #expect(try database.tasks.entries(of: task.id).isEmpty)
}

@Test func theBriefingTellsTheNextAgentWhatHappened() {
    let task = ProjectTask(projectID: UUID(), title: "Fix cancel", details: "Stop the whole process group.")
    let entries = [
        TaskEntry(taskID: task.id, kind: .handOff(from: nil, to: "dev", note: "")),
        TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Fix it", answer: "Group killed on cancel.", steps: ["edit_file Support.swift", "shell swift test"], error: nil)),
        TaskEntry(taskID: task.id, kind: .handOff(from: "dev", to: "review", note: "Check the diff")),
    ]
    let briefing = task.briefing(projectName: "ai-studio", entries: entries)
    #expect(briefing.contains("project ai-studio"))
    #expect(briefing.contains("Task: Fix cancel"))
    #expect(briefing.contains("Stop the whole process group."))
    #expect(briefing.contains("@dev was asked: Fix it"))
    #expect(briefing.contains("It used: edit_file Support.swift; shell swift test"))
    #expect(briefing.contains("@dev handed the task to @review: Check the diff"))
    #expect(task.briefing(projectName: "x", entries: []).contains("What has happened") == false)
}

@Test func aFailedTurnsErrorIsToldOnceNotAsAnAnswer() {
    let task = ProjectTask(projectID: UUID(), title: "Limit")
    let limit = "You've hit your usage limit."
    let entries = [TaskEntry(taskID: task.id, kind: .turn(agentID: "lead", prompt: "Go on", answer: "\(limit)\n\(limit)", steps: [], error: limit))]
    let briefing = task.briefing(projectName: "p", entries: entries)
    #expect(!briefing.contains("It answered:"))
    #expect(briefing.contains("It failed: \(limit)"))
}

@Test func aLongHistoryKeepsTheLatestEvents() {
    let task = ProjectTask(projectID: UUID(), title: "Long")
    let entries = (1...50).map { TaskEntry(taskID: task.id, kind: .handOff(from: "a", to: "b", note: "note \($0) " + String(repeating: "x", count: 300))) }
    let briefing = task.briefing(projectName: "p", entries: entries, limit: 2000)
    #expect(briefing.contains("note 50 "))
    #expect(!briefing.contains("note 1 "))
    #expect(briefing.contains("(earlier events left out)"))
}

@Test func taskChangesArriveForTheProject() async throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    var updates = database.tasks.changes(in: owner.id).makeAsyncIterator()
    #expect(try await updates.next()?.isEmpty == true)
    try database.tasks.add(ProjectTask(projectID: owner.id, title: "Watched"))
    #expect(try await updates.next()?.map(\.title) == ["Watched"])
}

@Test func deletingAGoalRemovesItsWholeBranchAndHistory() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let goal = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Ship task sources"))
    let first = try database.tasks.add(ProjectTask(projectID: owner.id, title: "GitHub source", parentID: goal.id, createdAt: .now.addingTimeInterval(-10)))
    let second = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Settings UI", parentID: goal.id))
    #expect(try database.tasks.subtasks(of: goal.id).map(\.id) == [first.id, second.id])
    let nested = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Test", parentID: first.id))
    try database.tasks.setStatus(.running, of: nested.id)
    let other = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Keep"))
    #expect(try database.tasks.remove(goal.id, expectingSubtasks: [first.id, second.id]) == nil)
    #expect(try database.tasks.task(nested.id)?.parentID == first.id)
    let removed = try database.tasks.remove(goal.id, expectingSubtasks: [first.id, second.id, nested.id])
    #expect(Set(removed?.map(\.id) ?? []) == [goal.id, first.id, second.id, nested.id])
    #expect(try database.tasks.tasks(in: owner.id).map(\.id) == [other.id])
    #expect(try database.tasks.entries(of: nested.id).isEmpty)
}

@Test func deletingASubtaskPreservesItsParentAndSibling() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let tasks = database.tasks
    let goal = try tasks.add(ProjectTask(projectID: owner.id, title: "Goal"))
    let keep = try tasks.add(ProjectTask(projectID: owner.id, title: "Keep", parentID: goal.id))
    let branch = try tasks.add(ProjectTask(projectID: owner.id, title: "Remove", parentID: goal.id))
    let source = UUID()
    let leaf = try tasks.add(ProjectTask(projectID: owner.id, title: "Nested",
                                         source: .item(source: source, reference: "T-1", url: ""), parentID: branch.id))
    try tasks.append(TaskEntry(taskID: leaf.id, kind: .worktree(branch: "test", folders: ["/repo": "/copy"])))
    let removed = try tasks.remove(branch.id)
    #expect(removed?.first?.id == leaf.id)
    #expect(removed?.first?.worktree?.folders == ["/repo": "/copy"])
    #expect(try tasks.dismissed(from: source) == ["T-1"])
    #expect(try tasks.task(goal.id) != nil)
    #expect(try tasks.task(keep.id)?.parentID == goal.id)
    #expect(try tasks.task(branch.id) == nil)
    #expect(try tasks.task(leaf.id) == nil)
}

@Test func tasksLeftRunningWaitForTheUserAfterARestart() throws {
    let database = try StudioDatabase()
    let here = try project(in: database)
    let other = try project(in: database)
    let running = try database.tasks.add(ProjectTask(projectID: here.id, title: "Was running"))
    try database.tasks.setStatus(.running, of: running.id)
    let queued = try database.tasks.add(ProjectTask(projectID: here.id, title: "Never started"))
    let elsewhere = try database.tasks.add(ProjectTask(projectID: other.id, title: "Other project"))
    try database.tasks.setStatus(.running, of: elsewhere.id)

    #expect(try database.tasks.interruptRunning(in: here.id) == 1)
    let statuses = Dictionary(uniqueKeysWithValues: try database.tasks.tasks(in: here.id).map { ($0.id, $0.status) })
    #expect(statuses[running.id] == .waiting)
    #expect(statuses[queued.id] == .queued)
    #expect(try database.tasks.tasks(in: other.id).first?.status == .running)
    #expect(try database.tasks.entries(of: running.id).last?.kind == .status(.waiting))
}

@Test func tasksOfARemovedSourceGoUnlessWorkedOn() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let gone = UUID(), kept = UUID()
    func item(_ source: UUID, _ reference: String) -> ProjectTask {
        ProjectTask(projectID: owner.id, title: reference, source: .item(source: source, reference: reference, url: ""))
    }
    let untouched = try database.tasks.add(item(gone, "a!1"))
    try database.tasks.append(TaskEntry(taskID: untouched.id, kind: .trackerComment(id: "1", author: "x", text: "LGTM")))
    let handed = try database.tasks.add(item(gone, "a!2"))
    try database.tasks.handOff(handed.id, to: "dev", note: "")
    let parent = try database.tasks.add(item(gone, "a!3"))
    try database.tasks.add(ProjectTask(projectID: owner.id, title: "Part", parentID: parent.id))
    let other = try database.tasks.add(item(kept, "b#1"))
    let own = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Mine"))

    #expect(try database.tasks.removeLeftovers(in: owner.id, keeping: [kept]) == 1)
    let left = Set(try database.tasks.tasks(in: owner.id).map(\.id))
    #expect(!left.contains(untouched.id))
    #expect(left.isSuperset(of: [handed.id, parent.id, other.id, own.id]))
}

@Test func aTrackersStateMovesItsTaskWhenItChanges() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
    let map: (SourceItem) -> TaskStatus? = { ["В разработке": .running, "Ревью": .review, "Создана": .queued][$0.state ?? ""] }
    func item(_ state: String) -> SourceItem {
        SourceItem(reference: "SHN-1", title: "Metrics", details: "", url: "", isOpen: true, state: state)
    }
    try database.tasks.sync([item("В разработке")], from: source, in: owner.id, status: map)
    var task = try #require(try database.tasks.tasks(in: owner.id).first)
    #expect(task.status == .running && task.trackerState == "В разработке")

    // Moved in AI Studio, the tracker unchanged: it stays where the user put it.
    try database.tasks.setStatus(.review, of: task.id)
    try database.tasks.sync([item("В разработке")], from: source, in: owner.id, status: map)
    #expect(try database.tasks.task(task.id)?.status == .review)

    // Moved in the tracker: it follows.
    try database.tasks.sync([item("Создана")], from: source, in: owner.id, status: map)
    task = try #require(try database.tasks.task(task.id))
    #expect(task.status == .queued && task.trackerState == "Создана")

    // A person's work isn't taken for an agent's left over: it stays running across launches.
    try database.tasks.sync([item("В разработке")], from: source, in: owner.id, status: map)
    #expect(try database.tasks.interruptRunning(in: owner.id) == 0)
    #expect(try database.tasks.task(task.id)?.status == .running)
}

/// Done pressed here while the tracker still shows the item open — the move on its way there — holds: only a
/// change in the tracker reopens it. A tracker without states reopens it once Done is old enough.
@Test func doneHereHoldsUntilTheTrackerChanges() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
    func item(_ state: String?) -> SourceItem {
        SourceItem(reference: "SHN-1", title: "Metrics", details: "", url: "", isOpen: true, state: state)
    }
    try database.tasks.sync([item("В разработке")], from: source, in: owner.id)
    let task = try #require(try database.tasks.tasks(in: owner.id).first)
    try database.tasks.setStatus(.done, of: task.id)
    try database.tasks.sync([item("В разработке")], from: source, in: owner.id)
    #expect(try database.tasks.task(task.id)?.status == .done)
    // Reopened there: back to the queue.
    try database.tasks.sync([item("Переоткрыта")], from: source, in: owner.id)
    #expect(try database.tasks.task(task.id)?.status == .queued)

    // Without states, a Done just pressed holds too.
    try database.tasks.setStatus(.done, of: task.id)
    var stateless = try #require(try database.tasks.task(task.id))
    stateless.trackerState = nil
    try database.tasks.update(stateless)
    try database.tasks.sync([item(nil)], from: source, in: owner.id)
    #expect(try database.tasks.task(task.id)?.status == .done)
}

/// A kept turn says what answered it and its tokens; turns kept before it did still read.
@Test func aKeptTurnKeepsWhatAnsweredItAndOldOnesStillRead() throws {
    let legacy = Data(#"{"turn":{"agentID":"dev","prompt":"Fix it","answer":"Done","steps":["edit_file a.swift"],"error":null}}"#.utf8)
    let old = try JSONDecoder().decode(TaskEntry.Kind.self, from: legacy)
    #expect(old == .turn(agentID: "dev", prompt: "Fix it", answer: "Done", steps: ["edit_file a.swift"], error: nil))
    var cost = TurnCost(engine: "Claude · opus · high", inputTokens: 120_000, outputTokens: 1_500)
    let earlier = try JSONDecoder().decode(TurnCost.self, from: JSONEncoder().encode(cost))
    #expect(earlier.inputEstimate == nil)
    cost.inputEstimate = Data(#"{"system":120}"#.utf8)
    let kept = TaskEntry.Kind.turn(agentID: "dev", prompt: "Fix it", answer: "Done", steps: [], error: nil, cost: cost)
    let read = try JSONDecoder().decode(TaskEntry.Kind.self, from: JSONEncoder().encode(kept))
    #expect(read == kept)

    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp"))
    let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "T"))
    try database.tasks.append(TaskEntry(taskID: task.id, kind: kept))
    #expect(try database.tasks.entries(of: task.id).map(\.kind) == [kept])
}

/// A task brought in from a tracker and deleted here stays deleted: its item, still open there, doesn't come back
/// with the next sync; other items still do.
@Test func aDeletedTrackerTaskStaysDeleted() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
    let items = [SourceItem(reference: "SHN-1", title: "Metrics", details: "", url: "", isOpen: true),
                 SourceItem(reference: "SHN-2", title: "Logs", details: "", url: "", isOpen: true)]
    try database.tasks.sync(items, from: source, in: owner.id)
    let metrics = try #require(try database.tasks.tasks(in: owner.id).first { $0.title == "Metrics" })
    try database.tasks.remove(metrics.id)
    #expect(try database.tasks.dismissed(from: source.id) == ["SHN-1"])
    let again = try database.tasks.sync(items + [SourceItem(reference: "SHN-3", title: "Alerts", details: "", url: "", isOpen: true)], from: source, in: owner.id)
    #expect(again.created.map(\.title) == ["Alerts"])
    #expect(try database.tasks.tasks(in: owner.id).map(\.title).sorted() == ["Alerts", "Logs"])
}

@Test func refreshRestoresOnlyMatchingOpenCardsDeletedBeforeTheRead() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
    let tasks = database.tasks
    func item(_ key: String, open: Bool = true, cancelled: Bool = false) -> SourceItem {
        SourceItem(reference: key, title: key, details: "", url: "", isOpen: open, isCancelled: cancelled)
    }
    let initial = try tasks.sync(["open", "closed", "cancelled", "filtered", "during"].map { item($0) },
                                 from: source, in: owner.id)
    for task in initial.created where task.title != "during" { try tasks.remove(task.id) }
    let snapshot = try tasks.dismissed(from: source.id)
    let during = try #require(initial.created.first { $0.title == "during" })
    try tasks.remove(during.id)
    let result = try tasks.sync([item("open"), item("open"), item("closed", open: false),
                                 item("cancelled", open: false, cancelled: true), item("during"), item("new")],
                                from: source, in: owner.id, restoring: snapshot)
    #expect(result.created.map(\.title) == ["new"])
    #expect(result.restored.count == 1)
    #expect(try tasks.tasks(in: owner.id).map(\.title).sorted() == ["new", "open"])
    #expect(try tasks.dismissed(from: source.id) == ["closed", "cancelled", "filtered", "during"])
}

/// A task passed on to another project keeps its link both ways in the database.
@Test func aPassedOnTaskKeepsItsLinks() throws {
    let database = try StudioDatabase()
    let code = try project(in: database)
    let deploy = try project(in: database)
    let first = try database.tasks.add(ProjectTask(projectID: code.id, title: "Cache the price list"))
    let second = try database.tasks.add(ProjectTask(projectID: deploy.id, title: "Cache the price list", source: .passed(project: code.id, task: first.id)))
    try database.tasks.append(TaskEntry(taskID: first.id, kind: .passedOn(project: deploy.id, projectName: "deploy", task: second.id, agent: "ops", note: "Roll out to stage", by: "dev")))

    #expect(try database.tasks.task(second.id)?.source == .passed(project: code.id, task: first.id))
    let entry = try #require(try database.tasks.entries(of: first.id).last)
    #expect(entry.kind == .passedOn(project: deploy.id, projectName: "deploy", task: second.id, agent: "ops", note: "Roll out to stage", by: "dev"))
}

/// A task's own worktrees are its latest worktree entry's, gone once an entry says they were removed.
@Test func aTasksWorktreesAreItsLatestEntrys() throws {
    let database = try StudioDatabase()
    var project = try project(in: database)
    #expect(!project.worktrees)
    project.worktrees = true
    try database.projects.update(project)
    #expect(try database.projects.all().first { $0.id == project.id }?.worktrees == true)

    let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "Cache prices"))
    #expect(try database.tasks.entries(of: task.id).worktree == nil)
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .worktree(branch: "ai/1-cache", folders: ["/repo": "/repo/.git/ai-studio-worktrees/1"])))
    let kept = try #require(try database.tasks.entries(of: task.id).worktree)
    #expect(kept.branch == "ai/1-cache" && kept.folders == ["/repo": "/repo/.git/ai-studio-worktrees/1"])
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .worktree(branch: "ai/1-cache", folders: [:])))
    #expect(try database.tasks.entries(of: task.id).worktree == nil)
}

@Test func aSourceIsNotReadMoreOftenThanEveryThirtySeconds() throws {
    var source = TaskSourceConfig(kind: .linear(team: "ENG"))
    #expect(source.refreshInterval == 30)
    source.refreshSeconds = 5
    #expect(source.refreshInterval == 30)
    source.refreshSeconds = 300
    #expect(source.refreshInterval == 300)
    // Sources saved before the interval was kept read as they were.
    var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as! [String: Any]
    saved["refreshSeconds"] = nil
    let old = try JSONDecoder().decode(TaskSourceConfig.self, from: JSONSerialization.data(withJSONObject: saved))
    #expect(old.refreshSeconds == nil && old.refreshInterval == 30)
}

@Test func aTasksHistoryArrivesOnlyWhenItChanges() async throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let watched = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Watched"))
    let other = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Other"))
    var updates = database.tasks.entryChanges(of: watched.id).makeAsyncIterator()
    #expect(try await updates.next()?.isEmpty == true)
    // Another task's history changing hands nothing on; this one's does.
    try database.tasks.append(TaskEntry(taskID: other.id, kind: .status(.running)))
    try database.tasks.append(TaskEntry(taskID: other.id, kind: .status(.waiting)))
    try database.tasks.append(TaskEntry(taskID: watched.id, kind: .status(.running)))
    #expect(try await updates.next()?.count == 1)
    // A same-length edit changes neither the row count nor the timestamp.
    let running = try #require(database.tasks.entries(of: watched.id).first)
    try database.tasks.rewrite(running.id, as: .status(.waiting))
    #expect(try await updates.next()?.first?.kind == .status(.waiting))
    let later = TaskEntry(taskID: watched.id, kind: .status(.done))
    try database.tasks.append(later)
    #expect(try await updates.next()?.count == 2)
    try database.tasks.retime(running.id, at: later.at.addingTimeInterval(-120))
    let revised = try #require(try await updates.next()?.first)
    #expect(abs(revised.at.timeIntervalSince(later.at) + 120) < 0.01)
    // A rewritten entry is seen too.
    let entry = try #require(database.tasks.entries(of: watched.id).first)
    try database.tasks.rewrite(entry.id, as: .status(.done))
    #expect(try await updates.next()?.first?.kind == .status(.done))
}

/// A task from a tracker renamed here keeps its name; its description still follows the tracker until rewritten too.
@Test func aRenamedTrackerTaskKeepsItsTitle() throws {
    let database = try StudioDatabase()
    let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/rename-\(UUID().uuidString)"))
    let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
    func item(_ title: String, _ details: String) -> SourceItem {
        SourceItem(reference: "SHN-1", title: title, details: details, url: "", isOpen: true)
    }
    func task() throws -> ProjectTask? { try database.tasks.tasks(from: source.id, in: project.id)["SHN-1"] }
    _ = try database.tasks.sync([item("Crash on start", "Steps")], from: source, in: project.id)
    // Not renamed: it follows the tracker.
    _ = try database.tasks.sync([item("Crash on launch", "Steps")], from: source, in: project.id)
    #expect(try task()?.title == "Crash on launch")
    // Renamed here: the tracker's new titles don't touch it, its description still comes.
    try database.tasks.rename(try #require(try task()).id, title: "Launch crash (iPad)", details: "Steps")
    _ = try database.tasks.sync([item("Crash on launch!", "Steps, and logs")], from: source, in: project.id)
    #expect(try task()?.title == "Launch crash (iPad)")
    #expect(try task()?.details == "Steps, and logs")
    // The description rewritten here stays too.
    try database.tasks.rename(try #require(try task()).id, title: "Launch crash (iPad)", details: "Mine")
    _ = try database.tasks.sync([item("Crash on launch!", "Steps, logs and a video")], from: source, in: project.id)
    #expect(try task()?.details == "Mine")
}

@Test func activitySeparatesAgentsProjectsAndMissingUsage() throws {
    let database = try StudioDatabase()
    let a = try project(in: database)
    let b = try project(in: database)
    let since = Date.now.addingTimeInterval(-60)
    for project in [a, b] {
        let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "Test"))
        for handle in ["dev", "qa"] {
            let cost = TurnCost(engine: "test", inputTokens: 10, outputTokens: 5, cachedTokens: 2)
            let answer = TaskEntry.Kind.turn(agentID: handle, prompt: "", answer: "ok", steps: [], error: nil, cost: cost)
            try database.tasks.append(TaskEntry(taskID: task.id, kind: answer))
            try database.tasks.append(TaskEntry(taskID: task.id, kind: answer, at: since.addingTimeInterval(-30)))
            try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: handle, prompt: "", answer: "", steps: [], error: "failed")))
        }
    }
    let report = try database.tasks.activity(handle: "dev", project: a.id, since: since)
    #expect(report.tasks == 1 && report.turns == 2 && report.errors == 1)
    #expect(report.measured == 1 && report.tokens == 15)
}

@Test func answerFeedbackFollowsTheAuthorAndCanBeCorrected() throws {
    let db = try StudioDatabase()
    let store = db.tasks
    let task = try store.add(ProjectTask(projectID: try project(in: db).id, title: "Test"))
    func add(_ text: String, error: String? = nil) throws -> UUID {
        let entry = TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "fix", answer: text, steps: [], error: error))
        try store.append(entry)
        return entry.id
    }
    let first = try add("Done")
    let second = try add("Done")
    let empty = try add("  ")
    let failed = try add("partial", error: "failed")
    try store.handOff(task.id, to: "review", note: "")
    #expect(try !store.setFeedback(.accepted, entryID: first, taskID: UUID()))
    for id in [empty, failed] { #expect(try !store.setFeedback(.accepted, entryID: id, taskID: task.id)) }
    try store.setFeedback(.accepted, entryID: first, taskID: task.id)
    try store.setFeedback(.rework, entryID: first, taskID: task.id)
    try store.setFeedback(.accepted, entryID: second, taskID: task.id)
    #expect(try store.feedback(for: task.id) == [first: .rework, second: .accepted])
    let report = try store.activity(handle: "dev", project: task.projectID, since: .now.addingTimeInterval(-60))
    #expect(report.accepted == 1 && report.rework == 1 && report.turns == 4)
    #expect(try store.activity(handle: "review", project: task.projectID, since: .now.addingTimeInterval(-60)).accepted == 0)
    try store.setFeedback(nil, entryID: first, taskID: task.id)
    #expect(try store.feedback(for: task.id) == [second: .accepted])
    try store.remove(task.id)
    #expect(try store.feedback(for: task.id).isEmpty)
}

@Test func reportCountsOnlyTurnsAcrossTheWholeTree() throws {
    let db = try StudioDatabase()
    let id = try project(in: db).id
    let goal = try db.tasks.add(ProjectTask(projectID: id, title: "Goal"))
    let a = try db.tasks.add(ProjectTask(projectID: id, title: "A", parentID: goal.id))
    let grandchild = try db.tasks.add(ProjectTask(projectID: id, title: "C", parentID: a.id))
    let b = try db.tasks.add(ProjectTask(projectID: id, title: "B", parentID: goal.id))
    let children = try db.tasks.allSubtasks(of: goal.id)
    #expect(children.map(\.id) == [a.id, b.id, grandchild.id])
    try db.tasks.append(TaskEntry(taskID: grandchild.id, kind: .turn(agentID: "dev", prompt: "Check", answer: "OK", steps: [], error: nil)))
    #expect(try db.tasks.answerCount(in: children.map(\.id)) == 1)
}

@Test func trainingExportKeepsOnlyApprovedSuccessfulAnswers() throws {
    func turn(_ text: String, error: String? = nil) -> TaskEntry {
        TaskEntry(taskID: UUID(), kind: .turn(agentID: "dev", prompt: "one\ntwo", answer: text, steps: [], error: error))
    }
    let accepted = turn("accepted"), rejected = turn("rejected"), failed = turn("partial", error: "failed")
    let result = try AnswerDataset.export([accepted, rejected, failed, turn("unrated")],
                                          ratings: [accepted.id: .accepted, rejected.id: .rework, failed.id: .accepted])
    #expect(result.split(separator: "\n").count == 1)
    #expect(result.contains("accepted"))
    #expect(!result.contains("partial"))
    try AnswerDataset.validate(result)
    #expect(throws: (any Error).self) { try AnswerDataset.validate(#"{"messages":[]}"#) }
}

@Test func costReportSeparatesCacheProvidersAndPeriods() throws {
    let db = try StudioDatabase()
    let id = try project(in: db).id
    for provider in ["one", "two"] {
        try db.usage.record(UsageRecord(projectID: id, agentID: "dev", provider: provider, model: "shared",
                                        inputTokens: 100, outputTokens: 10, cachedTokens: 60, cacheWriteTokens: 20))
    }
    try db.usage.record(UsageRecord(projectID: id, agentID: "dev", provider: "old", model: "shared",
                                    inputTokens: 50, outputTokens: 0, at: .distantPast))
    let costs = try db.usage.costs(projects: [id], since: .now.addingTimeInterval(-60))
    #expect(costs.count == 2)
    #expect(Set(costs.map(\.key)).count == 2)
    var rates = TokenRates()
    rates.input = 2
    rates.output = 4
    rates.read = 1
    rates.write = 3
    let ledger = try db.usage.ledger(projects: [id], since: .now.addingTimeInterval(-60))
    #expect(ledger.records.count == 2)
    let bill = UsageBill(ledger.records, rates: [costs[0].key: rates])
    #expect(bill.missing == 1 && bill.counts.total(includingCache: true) == 220)
    #expect(bill.subtotal == costs[0].amount(at: rates))
    #expect(bill.cached == Decimal(60) / 1_000_000 && bill.written == Decimal(60) / 1_000_000)
    #expect(UsageBill(ledger.records, rates: [:]).subtotal == nil)
    #expect(costs.first?.amount(at: rates) == Decimal(200) / 1_000_000)
    rates.read = -1
    #expect(costs.first?.amount(at: rates) == nil)
}

@Test func dependencyLinksRejectCyclesAndCrossProjectTargets() throws {
    let db = try StudioDatabase()
    let id = try project(in: db).id
    let a = try db.tasks.add(ProjectTask(projectID: id, title: "A"))
    let b = try db.tasks.add(ProjectTask(projectID: id, title: "B"))
    let c = try db.tasks.add(ProjectTask(projectID: id, title: "C"))
    try db.tasks.link(a.id, after: b.id)
    try db.tasks.link(a.id, after: b.id)
    try db.tasks.link(b.id, after: c.id)
    #expect(throws: DependencyFailure.cycle) { try db.tasks.link(c.id, after: a.id) }
    #expect(throws: DependencyFailure.cycle) { try db.tasks.link(a.id, after: a.id) }
    #expect(throws: DependencyFailure.differentProject) { try db.tasks.link(a.id, after: UUID()) }
    let links = try db.tasks.dependencies(of: b.id)
    #expect(links.count == 2)
    for link in links { try db.tasks.unlink(link) }
    #expect(try db.tasks.dependencies(of: b.id).isEmpty)
}

@Test func datasetPreflightFlagsCredentialPatternsAndConflictingReplies() throws {
    let line = #"{"messages":[{"role":"user","content":"question"},{"role":"assistant","content":"answer"}]}"#
    try AnswerDataset.validate(line)
    #expect(throws: AnswerDataset.Problem.self) { try AnswerDataset.validate(line + "\n" + line) }
    #expect(throws: AnswerDataset.Problem.self) {
        try AnswerDataset.validate(line + "\n" + line.replacingOccurrences(of: "answer", with: "alternative"))
    }
    #expect(throws: AnswerDataset.Problem.self) {
        try AnswerDataset.validate(line.replacingOccurrences(of: "answer", with: "password=example-value"))
    }
}

@Test func reviewedProjectSplitKeepsFamiliesTogether() throws {
    let db = try StudioDatabase()
    let id = try project(in: db).id
    func add(_ prompt: String, parent: UUID? = nil, rating: AnswerFeedback = .accepted) throws -> UUID {
        let task = try db.tasks.add(ProjectTask(projectID: id, title: prompt, parentID: parent))
        let entry = TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: prompt, answer: "ok", steps: [], error: nil))
        try db.tasks.append(entry)
        try db.tasks.setFeedback(rating, entryID: entry.id, taskID: task.id)
        return task.id
    }
    let a = try add("parent")
    _ = try add("child", parent: a)
    _ = try add("second")
    _ = try add("rejected", rating: .rework)
    #expect(throws: ProjectDataset.Failure.self) { try db.tasks.projectDataset(id) }
    _ = try add("third")
    let result = try db.tasks.projectDataset(id)
    #expect(result.files.allSatisfy { !$0.isEmpty && !$0.contains("rejected") })
    #expect(result.files.contains { $0.contains("parent") && $0.contains("child") })
    #expect(try db.tasks.projectDataset(id).files == result.files)
    let url = try result.save(in: FileManager.default.temporaryDirectory)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).count == 3)
    #expect(try ProjectDataset.open(in: url).files == result.files)
    try result.files[1].write(to: url.appending(path: "test.jsonl"), atomically: true, encoding: .utf8)
    #expect(throws: AnswerDataset.Problem.self) { try ProjectDataset.open(in: url) }
    #expect(throws: (any Error).self) { try result.save(in: url.deletingLastPathComponent()) }
}

/// A task cancelled in its tracker takes its subtasks with it rather than leaving them on the board; one with an
/// agent working in its subtree stays.
@Test func aCancelledItemsSubtasksGoWithIt() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .linear(team: "ENG"))
    let tasks = database.tasks
    func item(_ key: String, cancelled: Bool = false) -> SourceItem {
        SourceItem(reference: key, title: key, details: "", url: "", isOpen: !cancelled, isCancelled: cancelled)
    }
    let created = try tasks.sync([item("A"), item("B")], from: source, in: owner.id).created
    let a = try #require(created.first { $0.title == "A" }), b = try #require(created.first { $0.title == "B" })
    let child = try tasks.add(ProjectTask(projectID: owner.id, title: "child", parentID: a.id))
    _ = try tasks.add(ProjectTask(projectID: owner.id, title: "grandchild", parentID: child.id))
    var busy = try tasks.add(ProjectTask(projectID: owner.id, title: "busy", parentID: b.id))
    busy.status = .running
    busy.assignee = "dev"
    try tasks.update(busy)

    let result = try tasks.sync([item("A", cancelled: true), item("B", cancelled: true)], from: source, in: owner.id)
    #expect(result.cancelled == 1)
    #expect(try tasks.tasks(in: owner.id).map(\.title).sorted() == ["B", "busy"])
}

/// The worktrees of a task cancelled in its tracker, and of its subtasks, are handed back for removal from disk.
@Test func aCancelledItemReportsItsWorktrees() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .linear(team: "ENG"))
    let tasks = database.tasks
    func item(_ key: String, cancelled: Bool = false) -> SourceItem {
        SourceItem(reference: key, title: key, details: "", url: "", isOpen: !cancelled, isCancelled: cancelled)
    }
    let a = try #require(try tasks.sync([item("A")], from: source, in: owner.id).created.first)
    let child = try tasks.add(ProjectTask(projectID: owner.id, title: "child", parentID: a.id))
    try tasks.append(TaskEntry(taskID: a.id, kind: .worktree(branch: "task/a", folders: ["/repo": "/repo-wt/a"])))
    try tasks.append(TaskEntry(taskID: child.id, kind: .worktree(branch: "task/c", folders: ["/repo": "/repo-wt/c"])))

    let result = try tasks.sync([item("A", cancelled: true)], from: source, in: owner.id)
    #expect(Set(result.cancelledTasks.map(\.id)) == [a.id, child.id])
    #expect(result.cancelledTasks.first { $0.id == a.id }?.folders == ["/repo": "/repo-wt/a"])
    #expect(result.cancelledTasks.first { $0.id == child.id }?.branch == "task/c")
}

@Test func filteredUsageExportsPreserveUnknownPricesAndEscapeCells() throws {
    let record = UsageRecord(agentID: "=1+2", provider: "local", model: "a,\"b", inputTokens: 90,
                             outputTokens: 7, cachedTokens: 20, cacheWriteTokens: 10, estimated: true)
    let csv = String(decoding: try UsageExport.csv.data([record], rates: [:]), as: UTF8.self)
    #expect(csv.contains("\"'=1+2\",\"local\",\"a,\"\"b\",60,20,10,7,true,\r\n"))
    var rate = TokenRates()
    rate.input = 1
    let json = try UsageExport.json.data([record], rates: [record.rateKey: rate])
    let rows = try #require(JSONSerialization.jsonObject(with: json) as? [[String: Any]])
    #expect(rows.count == 1)
    #expect(rows.first?["usd"] as? Double == 0.00006)
    #expect(rows.first?["freshTokens"] as? Int == 60)
}
