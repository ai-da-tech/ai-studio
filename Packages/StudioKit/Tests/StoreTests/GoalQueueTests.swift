import Foundation
import Store
import Testing

@Suite struct GoalQueueTests {
    @Test func unavailableThenFailedThenRestoredAndAccepted() throws {
        let db = try StudioDatabase()
        let project = try db.projects.addLocal(folder: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let store = db.tasks
        let goal = try store.add(ProjectTask(projectID: project.id, title: "Goal", status: .running))
        let first = try store.add(ProjectTask(projectID: project.id, title: "First"))
        let child = try store.add(ProjectTask(projectID: project.id, title: "Next", status: .queued, parentID: goal.id))
        try store.link(child.id, after: first.id)
        var queue = GoalQueue()
        queue.autoStart = true
        queue.enqueue(child.id, choices: ["dev"])
        #expect(try !store.prerequisitesComplete(child.id))
        _ = try store.setStatus(.done, of: first.id)
        #expect(try store.prerequisitesComplete(child.id))
        #expect(queue.candidate(child.id, available: ["review"], load: [:], running: 0, projectLimit: 0, agentLimit: 0) == nil)
        #expect(queue.ordered == [child.id])
        queue.finish(child.id, accepted: false)
        let saved = try JSONEncoder().encode(queue)
        queue = try JSONDecoder().decode(GoalQueue.self, from: saved)
        #expect(queue.ordered.isEmpty)
        #expect(!queue.hasReadyRequests)
        #expect(queue.requests[child.id]?.failed == true)
        queue.requests[child.id]?.failed = false
        #expect(queue.hasReadyRequests)
        let agent = try #require(queue.candidate(child.id, available: ["dev"], load: [:], running: 0, projectLimit: 0, agentLimit: 0))
        try store.handOff(child.id, to: agent, note: child.title)
        queue.finish(child.id, accepted: try store.task(child.id)?.assignee == agent)
        #expect(queue.requests.isEmpty)
    }

    @Test func priorityCapacityAndLargeQueue() throws {
        var queue = GoalQueue()
        let ids = (0..<2000).map { _ in UUID() }
        for id in ids { queue.enqueue(id, choices: ["dev", "review"]) }
        let urgent = ids[900]
        queue.requests[urgent]?.priority = .urgent
        queue.requests[ids[0]]?.priority = .background
        let sorted = queue.ordered
        #expect(sorted.first == urgent)
        #expect(sorted.last == ids[0])
        #expect(Set(sorted) == Set(ids))
        let available: Set<String> = ["dev", "review"]
        #expect(queue.candidate(urgent, available: available, load: ["dev": 1], running: 1, projectLimit: 1, agentLimit: 0) == nil)
        #expect(queue.candidate(urgent, available: available, load: ["dev": 1], running: 1, projectLimit: 2, agentLimit: 1) == "review")
        #expect(queue.candidate(urgent, available: available, load: ["dev": 1, "review": 1], running: 2, projectLimit: 0, agentLimit: 1) == nil)
    }

    @Test func costSeparatesUnknownRates() {
        let records = ["a", "b"].map { UsageRecord(agentID: "dev", provider: $0, model: "same", inputTokens: 100, outputTokens: 5) }
        var rate = TokenRates()
        rate.input = 10
        let data = GoalOverview(tasks: [], links: [], records: records, rates: [records[0].rateKey: rate])
        #expect(data.bill.missing == 1)
        #expect(data.bill.subtotal == Decimal(1) / 1000)
        #expect(data.bills.count == 2)
    }

    @Test func templatesHaveOneLeadAndReadOnlyReview() {
        for template in [TeamTemplate.development, .inspection, .bugfix, .release] {
            let team = template.agents
            #expect(team.count(where: \.isCoordinator) == 1)
            #expect(Set(team.map(\.handle)).count == team.count)
            #expect(team.first { $0.handle == "review" }?.tools == .readOnly)
        }
    }
}
