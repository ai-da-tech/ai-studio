import Foundation
import Store
import Testing

private let ready = "READY https://github.com/o/r/pull/42"

private func finish(_ cycle: inout DeliveryCycle, _ reply: String) {
    cycle.complete(agent: cycle.agent ?? "", prompt: cycle.instructions, answer: reply, clean: true)
}

@Test func deliveryRequiresReviewAndTheSameMergedRequest() throws {
    var cycle = DeliveryCycle(lead: "owner")
    finish(&cycle, ready)
    #expect(cycle.agent == "review")
    finish(&cycle, "FIX")
    #expect(cycle.agent == "dev")
    finish(&cycle, ready)
    finish(&cycle, "PASSED")
    #expect(cycle.agent == "owner")
    finish(&cycle, "CONFIRM")
    #expect(cycle.agent == nil)
    cycle.merged(try #require(TaskReviewLink(URL(string: "https://github.com/o/r/pull/41")!)))
    #expect(cycle.phase == .confirmation)
    let link = try #require(cycle.link)
    cycle.merged(link)
    #expect(cycle.agent == "devops")
    finish(&cycle, "Deployment pending")
    #expect(cycle.phase == .finished)
}

@Test func deliveryStopsOnUnexpectedInputOrRepeatedFailures() {
    var cycle = DeliveryCycle(lead: "lead")
    for _ in 0..<3 {
        finish(&cycle, ready)
        finish(&cycle, "FIX")
    }
    #expect(cycle.phase == .stopped && cycle.fixes == 2)
    cycle = DeliveryCycle(lead: "lead")
    cycle.complete(agent: "dev", prompt: "different request", answer: ready, clean: true)
    #expect(cycle.phase == .stopped)
    cycle = DeliveryCycle(lead: "lead")
    finish(&cycle, ready)
    finish(&cycle, "FIX")
    finish(&cycle, ready + "1")
    #expect(cycle.phase == .stopped)
}

@Test func longRunsKeepTheAnswerAndRecentToolsInTheBriefing() {
    let task = ProjectTask(projectID: UUID(), title: "Work")
    let steps = (1...500).map { "read \($0)" }
    let entries = [TaskEntry(taskID: task.id, kind: .status(.waiting)),
                   TaskEntry(taskID: task.id, kind: .status(.running)),
                   TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Question", answer: "Latest result", steps: steps, error: nil))]
    let text = task.briefing(projectName: "Project", entries: entries, limit: 600)
    #expect(text.contains("Latest result") && text.contains("read 500"))
    #expect(!text.contains("read 123") && !text.contains("became waiting"))
}
