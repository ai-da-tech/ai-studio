import Foundation
import Store
import Testing

@Test func readingTasksKeepsBoardAndSidebarOrderAndCounts() throws {
    let database = try StudioDatabase()
    let owner = try database.projects.addLocal(folder: URL(filePath: "/tmp/sidebar-\(UUID().uuidString)"))
    let store = database.tasks
    let old = Date.now.addingTimeInterval(-30 * 86400)
    let first = try store.add(ProjectTask(projectID: owner.id, title: "Old", createdAt: old))
    let second = try store.add(ProjectTask(projectID: owner.id, title: "New"))
    _ = try store.add(ProjectTask(projectID: owner.id, title: "Child", parentID: second.id))
    _ = try store.add(ProjectTask(projectID: owner.id, title: "Expired", status: .done, createdAt: old))
    let hidden = try store.add(ProjectTask(projectID: owner.id, title: "Disabled source"))
    for id in [first.id, second.id, first.id] {
        _ = try store.transition(.review, of: id, origin: .opened)
        let roots = KanbanSettings.boardRoots(try store.tasks(in: owner.id), keepsDoneDays: 7) { $0.id != hidden.id }
        #expect(roots.map(\.id) == [second.id, first.id])
    }
}

@Test func sidebarHidesDoneRootsButKeepsTheirCardsAndAllowsReopening() {
    var root = ProjectTask(projectID: UUID(), title: "Goal", status: .done)
    let child = ProjectTask(projectID: root.projectID, title: "Child", status: .done, parentID: root.id)
    let other = ProjectTask(projectID: root.projectID, title: "Other tracker")
    func board() -> [ProjectTask] {
        KanbanSettings.boardRoots([root, child, other], keepsDoneDays: 0) { _ in true }
    }
    func sidebar() -> [ProjectTask] {
        KanbanSettings.sidebarRoots(board()) { $0.id != other.id }
    }
    #expect(board().map(\.id) == [root.id, other.id])
    #expect(sidebar().isEmpty)
    root.status = .queued
    #expect(sidebar().map(\.id) == [root.id])
    let rows = KanbanSettings.rows(sidebar(), expanded: [root.id]) { $0 == root.id ? [child] : [] }
    #expect(rows.map(\.task.id) == [root.id, child.id])
    root.status = .done
    #expect(sidebar().isEmpty)
    #expect(board().first?.status == .done)
}

@Test func sidebarSelectionOnlyMovesUpWhenCollapsed() {
    let root = ProjectTask(projectID: UUID(), title: "Root")
    let middle = ProjectTask(projectID: root.projectID, title: "Group", parentID: root.id)
    let child = ProjectTask(projectID: root.projectID, title: "Child", parentID: middle.id)
    func selected(_ expanded: Set<UUID>) -> UUID {
        KanbanSettings.sidebarSelection(child, expanded: expanded) { id in
            [root, middle, child].first { $0.id == id }
        }
    }
    #expect(selected([root.id, middle.id]) == child.id)
    #expect(selected([root.id]) == middle.id)
    #expect(selected([middle.id]) == root.id)
    #expect(selected([]) == root.id)
}

@Test func expandedBranchesKeepTheirOrderAndStopAtCycles() throws {
    let root = ProjectTask(projectID: UUID(), title: "Root")
    var chain = [root]
    for depth in 1...20 {
        chain.append(ProjectTask(projectID: root.projectID, title: String(depth), parentID: chain.last?.id))
    }
    let sibling = ProjectTask(projectID: root.projectID, title: "Sibling", parentID: root.id)
    let last = try #require(chain.last)
    let rows = KanbanSettings.rows([root], expanded: Set(chain.map(\.id))) { id in
        if id == last.id { return [root] }
        return (chain + [sibling]).filter { $0.parentID == id }
    }
    #expect(rows.map(\.task.id) == (chain + [sibling]).map(\.id))
    #expect(rows.map(\.depth) == Array(0...20) + [1])
    let all = KanbanSettings.rows([root], expanded: nil) { id in
        if id == last.id { return [root] }
        return (chain + [sibling]).filter { $0.parentID == id }
    }
    #expect(all.map(\.task.id) == rows.map(\.task.id))
    #expect(KanbanSettings.rows([root], expanded: []) { _ in [sibling] }.count == 1)
}

@Test func nestedActivityStaysOnItsBranchUntilRead() {
    let root = ProjectTask(projectID: UUID(), title: "Root")
    let middle = ProjectTask(projectID: root.projectID, title: "Group", parentID: root.id)
    let work = ProjectTask(projectID: root.projectID, title: "Work", status: .running, parentID: middle.id)
    let question = ProjectTask(projectID: root.projectID, title: "Question", status: .waiting, parentID: root.id)
    let other = ProjectTask(projectID: root.projectID, title: "Unrelated")
    let tasks = [question, middle, other, root, work]
    let activity = KanbanSettings.activity(tasks) { task in
        if task.id == work.id { return .init(working: true, news: 2) }
        if task.id == question.id { return .init(waiting: true, finished: true, news: 3) }
        return .init()
    }
    #expect(activity[root.id] == .init(working: true, waiting: true, finished: true, news: 5))
    #expect(activity[middle.id] == .init(working: true, news: 2))
    #expect(activity[other.id] == nil)
    let visible = KanbanSettings.boardRoots(tasks, keepsDoneDays: 0) { _ in true }
    #expect(visible.map(\.id) == [other.id, root.id])
    let families = KanbanSettings.families([(root.projectID, question), (root.projectID, work)]) { _, id in
        tasks.first { $0.id == id }
    }
    #expect(families.count == 1)
    #expect(families.filter(\.runningOnly).count == 1)
    let approving = KanbanSettings.families([(root.projectID, question), (root.projectID, work)], approvals: [question.id]) { _, id in
        tasks.first { $0.id == id }
    }
    #expect(approving.first?.runningOnly == false)
    #expect(approving.first?.hasApproval == true)
    #expect(approving.first?.approvalIDs == [question.id])
    #expect(families.filter(\.waiting).count == 1)
    #expect(families.first?.members.map(\.id) == [question.id, work.id])
    #expect(KanbanSettings.activity(tasks) { _ in .init() }.isEmpty)
}

@Test func reportsDoNotLookLikeApprovals() {
    let project = UUID()
    let root = ProjectTask(projectID: project, title: "Root", status: .running)
    let child = ProjectTask(projectID: project, title: "Review", status: .waiting, parentID: root.id)
    let nested = ProjectTask(projectID: project, title: "Test", status: .waiting, parentID: child.id)
    func signal(_ approval: String?) -> KanbanSettings.Activity.Indicator? {
        KanbanSettings.activity([root, child, nested]) { task in
            .init(working: task.id == root.id, waiting: task.status == .waiting, finished: task.id == child.id,
                  approval: task.id == nested.id ? approval : nil)
        }[root.id]?.indicator(for: root.status)
    }
    #expect(signal(nil) == .working)
    #expect(KanbanSettings.Activity(finished: true).indicator(for: .running) == .working)
    #expect(signal("Run tests") == .approval("Run tests"))
    #expect(KanbanSettings.Activity(waiting: true).indicator(for: .waiting) == .finished)
    #expect(KanbanSettings.Activity(finished: true, failed: true).indicator(for: .waiting) == .failed)
    #expect(KanbanSettings.Activity(finished: true).indicator(for: .done) == .status(.done))
}

@Test func latestTurnDeterminesFailureAfterReopening() throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: URL(filePath: "/tmp/failure-\(UUID().uuidString)"))
    let task = try db.tasks.add(ProjectTask(projectID: project.id, title: "Test"))
    for error in ["Build failed", nil] as [String?] {
        try db.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Run", answer: "", steps: [], error: error)))
        #expect(try db.tasks.failedTurns(in: [task.id]).contains(task.id) == (error != nil))
    }
}

@Test func activeBranchesResolveEachAncestorOncePerSnapshot() {
    let project = UUID()
    var chain = [ProjectTask(projectID: project, title: "Root", status: .running)]
    for depth in 1...500 {
        chain.append(ProjectTask(projectID: project, title: String(depth), status: .running, parentID: chain.last?.id))
    }
    let tasks = Dictionary(uniqueKeysWithValues: chain.map { ($0.id, $0) })
    for ordered in [chain, Array(chain.reversed())] {
        var calls = 0
        let rows = KanbanSettings.families(ordered.map { (project, $0) }) { _, id in
            calls += 1
            return tasks[id]
        }
        #expect(calls <= chain.count - 1)
        #expect(rows.count == 1)
        #expect(rows.first?.task.id == chain.first?.id)
        #expect(rows.first?.members.map(\.id) == ordered.map(\.id))
    }
}

@Test func missingParentsAndCyclesKeepSeparateSidebarRows() {
    let project = UUID()
    let missing = UUID()
    var first = ProjectTask(projectID: project, title: "First")
    let second = ProjectTask(projectID: project, title: "Second", parentID: first.id)
    first.parentID = second.id
    let tasks = [first, second, ProjectTask(projectID: project, title: "Third", parentID: missing),
                 ProjectTask(projectID: project, title: "Fourth", parentID: missing)]
    let rows = KanbanSettings.families(tasks.map { (project, $0) }) { _, id in tasks.first { $0.id == id } }
    #expect(rows.map(\.task.id) == tasks.map(\.id))
}

@Test func autoIsLimitedToTheChosenBranch() {
    let project = UUID()
    let lead = ProjectTask(projectID: project, title: "Goal")
    let child = ProjectTask(projectID: project, title: "Work", parentID: lead.id)
    let nested = ProjectTask(projectID: project, title: "Check", parentID: child.id)
    let other = ProjectTask(projectID: project, title: "Other")
    let foreign = ProjectTask(projectID: UUID(), title: "Foreign", parentID: lead.id)
    var tasks = Dictionary(uniqueKeysWithValues: [lead, child, nested, other].map { ($0.id, $0) })
    var choices: [UUID: Bool] = [lead.id: true]
    func inherits(_ task: ProjectTask) -> Bool {
        TaskBranch.inheritsAuto(task, lookup: { tasks[$0] }, choice: { choices[$0] })
    }
    #expect(inherits(child))
    #expect(inherits(nested))
    #expect(!inherits(other))
    #expect(!inherits(foreign))
    choices[child.id] = false
    #expect(!inherits(nested))
    choices.removeAll()
    #expect(!inherits(child))
    choices[lead.id] = true
    tasks[lead.id]?.parentID = child.id
    #expect(!inherits(nested))
    tasks[lead.id] = nil
    #expect(!inherits(child))
}
