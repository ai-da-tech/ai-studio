import Foundation
import Store
import Testing

@Test func tokenLimitsSeparateCacheAndPreserveTotal() throws {
    let database = try StudioDatabase()
    let id = UUID()
    for agent in ["lead", "dev"] {
        try database.usage.record(UsageRecord(taskID: id, agentID: agent, provider: "test", model: "test",
                                              inputTokens: 100, outputTokens: 10, cachedTokens: 80, cacheWriteTokens: 15))
    }
    let spend = try database.usage.spend(ofTask: id)
    #expect(TaskTokenMetric.total.key(id) == "tokenLimit." + id.uuidString)
    #expect(TaskTokenMetric.allCases.map { $0.used(spend) } == [220, 40, 160, 20])
    #expect(TaskTokenMetric.output.reached(20, spend: spend))
    #expect(!TaskTokenMetric.cached.reached(161, spend: spend))
    #expect(!TaskTokenMetric.total.reached(0, spend: spend))
}

@Test func spendSumsByAgentAndModel() throws {
    let database = try StudioDatabase()
    let project = UUID(), task = UUID(), other = UUID()
    for (agent, model, input, output, taskID) in [("coordinator", "gpt-5", 1000, 200, task), ("coordinator", "gpt-5", 500, 100, task),
                                                   ("scout", "gemini-flash-latest", 3000, 50, task), ("coordinator", "gpt-5", 9, 9, other)] {
        try database.usage.record(UsageRecord(projectID: project, taskID: taskID, agentID: agent, provider: "openAI", model: model, inputTokens: input, outputTokens: output))
    }
    let spend = try database.usage.spend(ofTask: task)
    #expect(spend.map(\.agentID) == ["scout", "coordinator"])
    let coordinator = try #require(spend.last)
    #expect(coordinator.inputTokens == 1500 && coordinator.outputTokens == 300)
    #expect(try database.usage.spend(ofProject: project, since: .now.addingTimeInterval(-60)).reduce(0) { $0 + $1.tokens } == 4868)
    #expect(try database.usage.spend(ofProject: project, since: .now.addingTimeInterval(60)).isEmpty)
}

@Test func aTasksTurnsComeInTheOrderTheyWereMade() throws {
    let database = try StudioDatabase()
    let task = UUID(), start = Date(timeIntervalSince1970: 1_800_000_000)
    for (offset, model) in [(60.0, "b"), (0, "a"), (30, "c")] {
        try database.usage.record(UsageRecord(taskID: task, agentID: "dev", provider: "openAI", model: model, inputTokens: 1, outputTokens: 1, at: start + offset))
    }
    try database.usage.record(UsageRecord(taskID: UUID(), agentID: "dev", provider: "openAI", model: "z", inputTokens: 1, outputTokens: 1))
    #expect(try database.usage.records(ofTask: task).map(\.model) == ["a", "c", "b"])
}

@Test func cacheWritesAreKeptAndSummed() throws {
    let database = try StudioDatabase()
    let project = UUID(), task = UUID()
    try database.usage.record(UsageRecord(projectID: project, taskID: task, agentID: "dev", provider: "cli:claude", model: "Claude Code",
                                          inputTokens: 1000, outputTokens: 10, cachedTokens: 700, cacheWriteTokens: 250))
    try database.usage.record(UsageRecord(projectID: project, taskID: task, agentID: "dev", provider: "cli:claude", model: "Claude Code",
                                          inputTokens: 1000, outputTokens: 10, cachedTokens: 950, cacheWriteTokens: 40))
    let spend = try #require(try database.usage.spend(ofTask: task).first)
    #expect(spend.cachedTokens == 1650 && spend.cacheWriteTokens == 290)
    #expect(try database.usage.spendByTask(ofProject: project, since: .distantPast).first?.cacheWriteTokens == 290)
}

@Test func guessedTokensAreSummedApart() throws {
    let database = try StudioDatabase()
    let project = UUID(), task = UUID()
    try database.usage.record(UsageRecord(projectID: project, taskID: task, agentID: "kilo", provider: "acp", model: "kilo", inputTokens: 900, outputTokens: 100, estimated: true))
    try database.usage.record(UsageRecord(projectID: project, taskID: task, agentID: "kilo", provider: "acp", model: "kilo", inputTokens: 50, outputTokens: 5))
    let spend = try #require(database.usage.spend(ofTask: task).first)
    #expect(spend.tokens == 1055 && spend.estimatedTokens == 1000)
    let byTask = try #require(database.usage.spendByTask(ofProject: project, since: .distantPast).first)
    #expect(byTask.estimatedTokens == 1000)
}

/// A turn that told no tokens adds no row: Claude Code's turn end wrote 0/0 records.
@Test func aRecordOfNoTokensIsLeftOut() throws {
    let database = try StudioDatabase()
    let task = UUID()
    try database.usage.record(UsageRecord(taskID: task, agentID: "dev", provider: "claudeSubscription", model: "opus", inputTokens: 0, outputTokens: 0))
    try database.usage.record(UsageRecord(taskID: task, agentID: "dev", provider: "claudeSubscription", model: "opus", inputTokens: 0, outputTokens: 0, cachedTokens: 5))
    #expect(try database.usage.records(ofTask: task).map(\.cachedTokens) == [5])
}

/// A goal's spend sums its subtasks' at every level, and comes apart by task (the user, 2026-12-16).
@Test func aGoalSumsItsSubtasksSpend() throws {
    let database = try StudioDatabase()
    let owner = try database.projects.addLocal(folder: URL(filePath: "/tmp/goal-spend-\(UUID().uuidString)"))
    let goal = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Goal", assignee: "lead"))
    let child = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Code", assignee: "dev", parentID: goal.id))
    let grandchild = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Deploy", assignee: "devops", parentID: child.id))
    let quiet = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Docs", parentID: goal.id))
    let elsewhere = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Other"))
    for (task, agent, input, cached) in [(goal, "lead", 100, 50), (child, "dev", 1000, 900), (grandchild, "devops", 10, 0), (elsewhere, "dev", 7, 0)] {
        try database.usage.record(UsageRecord(projectID: owner.id, taskID: task.id, agentID: agent, provider: "anthropic", model: "opus",
                                              inputTokens: input, outputTokens: 1, cachedTokens: cached))
    }
    let tree = try database.tasks.allSubtasks(of: goal.id)
    #expect(tree.map(\.id) == [child.id, quiet.id, grandchild.id])
    let ids = [goal.id] + tree.map(\.id)
    #expect(try database.usage.spend(inTaskTree: goal.id) == database.usage.spend(ofTasks: ids))
    #expect(try database.usage.spend(inTaskTree: child.id) == database.usage.spend(ofTasks: [child.id, grandchild.id]))
    #expect(try database.usage.spend(inTaskTree: quiet.id).isEmpty)
    #expect(try database.usage.spend(ofTasks: ids).reduce(0) { $0 + $1.tokens } == 1113)
    let root = try database.tasks.goalID(for: grandchild)
    #expect(root == goal.id)
    #expect(try database.usage.goalLimitReached(1113, root: root))
    #expect(try !database.usage.goalLimitReached(1114, root: root))
    #expect(try !database.usage.goalLimitReached(0, root: root))
    #expect(TaskTokenMetric.goalKey(root) != TaskTokenMetric.total.key(root))
    let byTask = Dictionary(uniqueKeysWithValues: try database.usage.spendByTask(ids).compactMap { item in item.taskID.map { ($0, item) } })
    #expect(byTask[goal.id]?.tokens == 101)
    #expect(byTask[child.id]?.cachedTokens == 900)
    #expect(byTask[grandchild.id]?.tokens == 11)
    #expect(byTask[quiet.id] == nil)
    #expect(byTask[elsewhere.id] == nil)
    #expect(try database.usage.records(ofTasks: ids).count == 3)
}

@Test func taskReportAgreesAcrossTasksModelsAndAgents() throws {
    let database = try StudioDatabase()
    let parent = UUID(), child = UUID()
    let rows = [
        UsageRecord(taskID: parent, agentID: "lead", provider: "test", model: "a", inputTokens: 100, outputTokens: 8, cachedTokens: 70, cacheWriteTokens: 20),
        UsageRecord(taskID: child, agentID: "dev", provider: "test", model: "a", inputTokens: 12, outputTokens: 0, cachedTokens: 12),
        UsageRecord(taskID: child, agentID: "dev", provider: "test", model: "b", inputTokens: 30, outputTokens: 2, cachedTokens: 5, estimated: true)
    ]
    for row in rows { try database.usage.record(row) }
    let records = try database.usage.records(ofTasks: [parent, child])
    let report = TokenBreakdown(records)
    #expect(report.fresh == 35 && report.written == 20 && report.cached == 87 && report.generated == 10)
    let chip = try database.usage.spend(ofTasks: [parent, child]).reduce(0) { $0 + $1.tokens - $1.cachedTokens }
    #expect(report.total(includingCache: false) == chip)
    for include in [false, true] {
        let total = report.total(includingCache: include)
        #expect(total == (include ? 152 : 65))
        #expect(report.guessed(includingCache: include) == (include ? 32 : 27))
        for groups in [Dictionary(grouping: records, by: \.taskID).values.map(TokenBreakdown.init),
                       Dictionary(grouping: records, by: \.model).values.map(TokenBreakdown.init),
                       Dictionary(grouping: records, by: \.agentID).values.map(TokenBreakdown.init)] {
            #expect(groups.reduce(0) { $0 + $1.total(includingCache: include) } == total)
        }
    }
}
