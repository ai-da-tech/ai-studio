import Foundation
import Store
import Testing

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
