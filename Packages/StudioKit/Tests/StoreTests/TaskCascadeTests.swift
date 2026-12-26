import Foundation
import Store
import Testing

private func claimed(_ prompt: String?, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    try #require(prompt, sourceLocation: sourceLocation)
}

private func check(_ condition: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(condition, sourceLocation: sourceLocation)
}

@Test func parallelCascadeWaitsForEveryBranchAndRejectsLateTurns() throws {
    let root = UUID()
    var plan = CascadePlan(name: "Release", main: [.init("lead", "Verify")])
    plan.main[0].confirm = true
    plan.branches = ["API", "UI"].map { .init($0, steps: [.init("dev", "Implement"), .init("review", "Check")]) }
    var run = TaskCascade(root: root, plan: plan)
    for path in run.paths.dropLast() {
        check(run.claim(root, approved: true) == nil)
        let prompt = try claimed(run.claim(path.id))
        check(run.claim(path.id) == nil)
        check(!run.receive(path.id, agent: "review", prompt: prompt, answer: "PASSED", clean: true))
        check(run.receive(path.id, agent: "dev", prompt: prompt, answer: "PASSED", clean: true))
        let review = try claimed(run.claim(path.id))
        check(run.receive(path.id, agent: "review", prompt: review, answer: "Issue\nFIX", clean: true))
        let retry = try claimed(run.claim(path.id))
        #expect(retry.contains("Issue"))
        check(!run.receive(path.id, agent: "dev", prompt: prompt, answer: "PASSED", clean: true))
        check(run.receive(path.id, agent: "dev", prompt: retry, answer: "PASSED", clean: true))
        let secondReview = try claimed(run.claim(path.id))
        check(run.receive(path.id, agent: "review", prompt: secondReview, answer: path.title + " OK\nPASSED", clean: true))
    }
    check(run.claim(root) == nil)
    let final = try claimed(run.claim(root, approved: true))
    #expect(final.contains("API OK") && final.contains("UI OK"))
    check(run.receive(root, agent: "lead", prompt: final, answer: "PASSED", clean: true))
    #expect(!run.active)
}

@Test func cascadeStopsOnFailureAndRequiresExplicitRetry() throws {
    let root = UUID()
    var plan = CascadePlan(name: "Check", main: [.init("dev", "Implement"), .init("review", "Check")])
    plan.limit = 0
    var run = TaskCascade(root: root, plan: plan)
    for (answer, clean, expected) in [("PASSED", false, TaskCascade.Result.interrupted), ("ok", true, .invalid), ("BLOCKED", true, .blocked)] {
        let prompt = try claimed(run.claim(root, approved: true))
        check(run.receive(root, agent: "dev", prompt: prompt, answer: answer, clean: clean))
        #expect(run.events.last?.result == expected)
        check(run.claim(root) == nil)
    }
    let prompt = try claimed(run.claim(root, approved: true))
    check(run.receive(root, agent: "dev", prompt: prompt, answer: "PASSED", clean: true))
    let review = try claimed(run.claim(root))
    check(run.receive(root, agent: "review", prompt: review, answer: "Issue\nFIX", clean: true))
    #expect(run.events.last?.result == .limit)
    check(run.claim(root) == nil)
    run.stop()
    check(run.claim(root, approved: true) == nil)
}

@Test func cascadePersistsAndRejectsCompetingUpdates() throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: URL(filePath: "/tmp/\(UUID())"))
    let root = try db.tasks.add(ProjectTask(projectID: project.id, title: "Work"))
    var plan = CascadePlan(name: "Feature", main: [.init("lead", "Verify")])
    plan.branches = [.init("API", steps: [.init("dev", "Implement")])]
    try db.tasks.saveTemplate(plan, project: project.id)
    #expect(try db.tasks.cascadeTemplates(project: project.id) == [plan])
    var run = try db.tasks.startCascade(plan, on: root.id)
    #expect(throws: (any Error).self) { try db.tasks.startCascade(plan, on: root.id) }
    let child = try #require(db.tasks.subtasks(of: root.id).first)
    let prompt = try claimed(run.claim(child.id))
    try db.tasks.saveCascade(run, replacing: 0)
    #expect(throws: TaskStore.CascadeError.self) { try db.tasks.saveCascade(run, replacing: 0) }
    var restored = try #require(db.tasks.cascades(project: project.id).first)
    #expect(restored == run)
    restored.interrupt(child.id)
    check(restored.claim(child.id) == nil)
    check(restored.claim(child.id, approved: true) != nil)
    check(!restored.receive(child.id, agent: "dev", prompt: prompt, answer: "PASSED", clean: true))
}

@Test func delegatedCascadeSubmitsOnlyTheFinalReviewToLead() throws {
    let db = try StudioDatabase()
    let project = try db.projects.addLocal(folder: URL(filePath: "/tmp/\(UUID())"))
    let goal = try db.tasks.add(ProjectTask(projectID: project.id, title: "Work", status: .running, assignee: "lead"))
    var child = ProjectTask(projectID: project.id, title: "API", parentID: goal.id)
    child.createdByLead = "lead"
    let task = try db.tasks.add(child)
    var plan = CascadePlan(name: "Code", main: [.init("dev", "Implement"), .init("review", "Inspect")])
    #expect(plan.acceptsAssignment(to: "dev", lead: "lead"))
    #expect(!plan.acceptsAssignment(to: "review", lead: "lead"))
    var run = try db.tasks.startCascade(plan, on: task.id, assignment: "Support pagination")
    for step in plan.main {
        let version = run.revision
        let prompt = try claimed(run.claim(task.id))
        #expect(prompt.contains("Support pagination"))
        try db.tasks.saveCascade(run, replacing: version)
        try db.tasks.handOff(task.id, to: step.agent, note: prompt)
        try db.tasks.setStatus(.running, of: task.id)
        let answer = "Checks passed\nPASSED"
        try db.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: step.agent, prompt: prompt, answer: answer, steps: [], error: nil)))
        check(run.receive(task.id, agent: step.agent, prompt: prompt, answer: answer, clean: true))
        try db.tasks.saveCascade(run, replacing: version + 1)
        if run.active { #expect(try db.tasks.task(task.id)?.status == .running) }
    }
    #expect(!run.active)
    #expect(try db.tasks.submitForReview(task.id, lead: "lead"))
    #expect(try db.tasks.task(task.id)?.assignee == "review")
    plan.main.append(.init("lead", "Summarize"))
    #expect(!plan.acceptsAssignment(to: "dev", lead: "lead"))
    plan.branches = [.init("Other", steps: plan.main)]
    #expect(!plan.acceptsAssignment(to: "dev", lead: "lead"))
}

@Test func manualCascadePersistsAcceptanceAndRoutesFixesByIdentity() throws {
    let root = UUID()
    var plan = CascadePlan(name: "Manual", main: [.init("dev", "A"), .init("dev", "B"), .init("review", "C")])
    plan.main[0].acceptResult = true
    plan.main[2].fixTarget = plan.main[0].id
    #expect(plan.valid)
    var run = TaskCascade(root: root, plan: plan)
    let prompt = try claimed(run.claim(root))
    run.receive(root, agent: "dev", prompt: prompt, answer: "OK\nPASSED", clean: true)
    run = try JSONDecoder().decode(TaskCascade.self, from: JSONEncoder().encode(run))
    check(run.claim(root, approved: true) == nil)
    var retry = run
    check(retry.requestRetry(root))
    check(!retry.accept(root))
    check(retry.claim(root, approved: true) != nil)
    check(run.accept(root))
    check(!run.accept(root))
    let second = try claimed(run.claim(root))
    run.receive(root, agent: "dev", prompt: second, answer: "PASSED", clean: true)
    let review = try claimed(run.claim(root))
    run.receive(root, agent: "review", prompt: review, answer: "repair A\nFIX", clean: true)
    #expect(run.paths.first?.index == 0)
    #expect(run.paths.first?.fixes == 1)
    plan.main.removeFirst()
    #expect(!plan.valid)
}

@Test func deliveryCascadeWaitsForVerifiedMergeAndResumesMonitoring() throws {
    let root = UUID()
    var step = CascadePlan.Step("dev", "Delivery")
    step.deliveryLead = "lead"
    let plan = CascadePlan(name: "Delivery", main: [step])
    #expect(!plan.acceptsAssignment(to: "dev", lead: "lead"))
    var run = TaskCascade(root: root, plan: plan)
    for (role, answer) in [("dev", "READY https://github.com/a/b/pull/1"), ("review", "FIX"),
                           ("dev", "READY https://github.com/a/b/pull/1"), ("review", "PASSED"), ("lead", "CONFIRM")] {
        let prompt = try claimed(run.claim(root))
        check(run.receive(root, agent: role, prompt: prompt, answer: answer, clean: true))
    }
    run = try JSONDecoder().decode(TaskCascade.self, from: JSONEncoder().encode(run))
    check(run.claim(root, approved: true) == nil)
    let other = try #require(TaskReviewLink(URL(string: "https://github.com/a/b/pull/2")!))
    check(!run.merged(other))
    let link = try #require(run.paths.last?.delivery?.link)
    check(run.merged(link))
    let prompt = try claimed(run.claim(root))
    check(run.receive(root, agent: "devops", prompt: prompt, answer: "Published", clean: true))
    #expect(!run.active)
}
