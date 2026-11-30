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
    #expect(abs(coordinator.cost(input: 2, output: 10) - 0.006) < 1e-9)
    #expect(try database.usage.spend(ofProject: project, since: .now.addingTimeInterval(-60)).reduce(0) { $0 + $1.tokens } == 4868)
    #expect(try database.usage.spend(ofProject: project, since: .now.addingTimeInterval(60)).isEmpty)
}
