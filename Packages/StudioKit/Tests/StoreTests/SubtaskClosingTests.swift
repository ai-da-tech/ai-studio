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

/// Goals done before this closed their subtasks: those still open close when the project opens.
@Test func subtasksLeftOpenUnderADoneGoalClose() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let goal = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Goal", status: .done))
    let open = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Open", status: .waiting, parentID: goal.id))
    let active = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Active goal"))
    let kept = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Kept", parentID: active.id))
    #expect(try database.tasks.closeSubtasksOfDoneGoals(in: owner.id).map(\.id) == [open.id])
    #expect(try database.tasks.task(open.id)?.status == .done)
    #expect(try database.tasks.task(kept.id)?.status == .queued)
    #expect(try database.tasks.closeSubtasksOfDoneGoals(in: owner.id).isEmpty)
}

/// An item closed in the tracker closes its task's subtasks; one of them from the same tracker, still open there and
/// read after, stays done — not written back as it was read, nor reopened at once as an item closed there would be.
@Test func aGoalClosedInItsTrackerClosesItsSubtasks() throws {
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
    #expect(result.closed == 1)
    #expect(result.closedSubtasks.map(\.id) == [child.id])
    #expect(try database.tasks.task(child.id)?.status == .done)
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
