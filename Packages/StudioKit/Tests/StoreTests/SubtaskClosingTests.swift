import Foundation
import Store
import Testing

private func project(in database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/subtasks-\(UUID().uuidString)"))
}

/// A goal done closes what is under it, at every level; what was done already stays as it was.
@Test func aDoneGoalClosesItsSubtasks() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let goal = try database.tasks.add(ProjectTask(projectID: owner.id, title: "CSI: digital rouble"))
    let child = try database.tasks.add(ProjectTask(projectID: owner.id, title: "RD-530", status: .waiting, parentID: goal.id))
    let grandchild = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Tests", status: .running, parentID: child.id))
    let finished = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Spec", status: .done, parentID: goal.id))
    let other = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Unrelated"))

    let closed = try database.tasks.setStatus(.done, of: goal.id)
    #expect(Set(closed.map(\.id)) == [child.id, grandchild.id])
    let tasks = Dictionary(uniqueKeysWithValues: try database.tasks.tasks(in: owner.id).map { ($0.id, $0) })
    #expect(tasks[child.id]?.status == .done)
    #expect(tasks[grandchild.id]?.status == .done)
    #expect(tasks[other.id]?.status == .queued)
    #expect(try database.tasks.entries(of: child.id).map(\.kind) == [.closedWithGoal(goal: "CSI: digital rouble")])
    #expect(try database.tasks.entries(of: grandchild.id).map(\.kind) == [.closedWithGoal(goal: "RD-530")])
    #expect(try database.tasks.entries(of: finished.id).isEmpty)
    // Another status closes nothing.
    try database.tasks.setStatus(.queued, of: goal.id)
    let reopened = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Later", parentID: goal.id))
    #expect(try database.tasks.setStatus(.waiting, of: goal.id).isEmpty)
    #expect(try database.tasks.task(reopened.id)?.status == .queued)
}

@Test func automaticCompletionRequiresEvidenceEvenWithoutChildren() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let goal = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Goal", status: .waiting))
    for origin in [TaskStore.StatusOrigin.agent, .lead] {
        #expect(throws: TaskStore.UnfinishedTasks.self) {
            try database.tasks.transition(.done, of: goal.id, origin: origin)
        }
    }
    #expect(try database.tasks.task(goal.id)?.status == .waiting)
}

@Test func deploymentRequiresTwoReportsAndNoOutstandingWork() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let store = database.tasks
    let goal = try store.add(ProjectTask(projectID: owner.id, title: "Release", status: .running, assignee: "lead"))
    var child = ProjectTask(projectID: owner.id, title: "Deploy", status: .running, assignee: "devops", parentID: goal.id)
    child.createdByLead = "lead"
    try store.add(child)
    func finish() throws -> Bool {
        try store.finishAfterDeployment(goal.id, deployment: child.id, lead: "lead", verification: "Verified release in production")
    }
    try store.append(TaskEntry(taskID: child.id, kind: .turn(agentID: "devops", prompt: "", answer: "Failed", steps: [], error: "timeout")))
    #expect(try !store.submitForReview(child.id, lead: "lead"))
    #expect(try !finish())
    try store.append(TaskEntry(taskID: child.id, kind: .turn(agentID: "devops", prompt: "", answer: "Published v1", steps: [], error: nil)))
    #expect(try store.submitForReview(child.id, lead: "lead"))
    #expect(try !finish())
    #expect(try store.recordLeadResult("Verified v1", for: child.id, goal: goal.id, lead: "lead"))
    let other = try store.add(ProjectTask(projectID: owner.id, title: "Checks", parentID: goal.id))
    #expect(try !finish())
    try store.setStatus(.done, of: other.id)
    #expect(try finish())
    #expect(try store.task(goal.id)?.status == .done)
    #expect(try !finish())
}

@Test func jiraNeedsAnExactTerminalStateAndCompletedChildren() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let store = database.tasks
    let source = TaskSourceConfig(kind: .jira(site: "https://example.com", email: "a@example.com", jql: ""))
    let open = SourceItem(reference: "A-1", title: "A", details: "", url: "", isOpen: true)
    let closed = SourceItem(reference: "A-1", title: "A", details: "", url: "", isOpen: false, state: "Released")
    let goal = try #require(try store.sync([open], from: source, in: owner.id).created.first)
    let child = try store.add(ProjectTask(projectID: owner.id, title: "Check", parentID: goal.id))
    #expect(try store.sync([closed], from: source, in: owner.id, jiraDoneState: "Released").closed == 0)
    #expect(try store.task(child.id)?.status == .queued)
    try store.setStatus(.done, of: child.id)
    #expect(try store.sync([closed], from: source, in: owner.id, jiraDoneState: "Other").closed == 0)
    #expect(try store.sync([closed], from: source, in: owner.id, followsStatus: false, jiraDoneState: "Released").closed == 0)
    #expect(try store.sync([closed], from: source, in: owner.id, jiraDoneState: "Released").closed == 1)
}

@Test func githubClosureDoesNotCloseTheGoalOrItsChildren() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
    func item(_ reference: String, open: Bool) -> SourceItem {
        SourceItem(reference: reference, title: reference, details: "", url: "https://github.com/acme/app/issues/\(reference)", isOpen: open)
    }
    try database.tasks.sync([item("1", open: true), item("2", open: true)], from: source, in: owner.id)
    let tasks = try database.tasks.tasks(from: source.id, in: owner.id)
    var child = try #require(tasks["2"])
    child.parentID = try #require(tasks["1"]).id
    try database.tasks.update(child)

    let result = try database.tasks.sync([item("1", open: false), item("2", open: true)], from: source, in: owner.id)
    #expect(result.closed == 0)
    #expect(result.closedSubtasks.isEmpty)
    #expect(try database.tasks.task(child.id)?.status == .queued)
}

@Test func openingAndPausingHaveDifferentEffectsOnDeepWork() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let store = database.tasks
    let root = try store.add(ProjectTask(projectID: owner.id, title: "Root"))
    let middle = try store.add(ProjectTask(projectID: owner.id, title: "Group", parentID: root.id))
    let work = try store.add(ProjectTask(projectID: owner.id, title: "Build", status: .running, parentID: middle.id))
    let approval = try store.add(ProjectTask(projectID: owner.id, title: "Approval", status: .waiting, parentID: middle.id))
    let question = try store.add(ProjectTask(projectID: owner.id, title: "Question", status: .waiting, parentID: middle.id))
    let unrelated = try store.add(ProjectTask(projectID: owner.id, title: "Other", status: .running))
    _ = try store.transition(.review, of: root.id, origin: .opened)
    #expect(try store.task(work.id)?.status == .running)
    #expect(throws: TaskStore.UnfinishedTasks.self) {
        try store.transition(.done, of: root.id, origin: .agent)
    }
    #expect(try store.task(root.id)?.status == .review)
    #expect(try store.entries(of: root.id).count == 1)
    let change = try #require(try store.transition(.queued, of: root.id, activeSessions: [approval.id]))
    #expect(Set(change.paused.map(\.id)) == [work.id, approval.id])
    #expect(try store.task(work.id)?.status == .queued)
    #expect(try store.task(question.id)?.status == .waiting)
    #expect(try store.task(unrelated.id)?.status == .running)
    #expect(throws: TaskStore.UnfinishedTasks.self) {
        try store.transition(.done, of: root.id, origin: .lead)
    }
    try store.setStatus(.done, of: root.id)
    #expect(try store.task(question.id)?.status == .done)
}
