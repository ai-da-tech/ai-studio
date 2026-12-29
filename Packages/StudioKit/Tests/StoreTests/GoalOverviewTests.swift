import Foundation
import Store
import Testing

@Suite struct GoalOverviewTests {
    @Test func dependenciesAndLoadSpanGoalsButStayInTheProject() throws {
        let db = try StudioDatabase()
        let project = try db.projects.addLocal(folder: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let other = try db.projects.addLocal(folder: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let store = db.tasks
        let first = try store.add(ProjectTask(projectID: project.id, title: "First", status: .running, assignee: "dev"))
        let second = try store.add(ProjectTask(projectID: project.id, title: "Second", status: .running, assignee: "dev"))
        let waiting = try store.add(ProjectTask(projectID: project.id, title: "Waiting", status: .waiting, assignee: "review", parentID: second.id))
        try store.link(waiting.id, after: first.id)
        #expect(try store.projectDependencies(other.id).isEmpty)
        let links = try store.projectDependencies(project.id)
        let tasks = try store.tasks(in: project.id)
        #expect(GoalOverview.loadByAgent(tasks) == ["dev": 2])
        #expect(GoalOverview(tasks: tasks, links: links, records: []).blockers[waiting.id]?.first?.id == first.id)
        _ = try store.setStatus(.done, of: first.id)
        let refreshed = try store.tasks(in: project.id)
        #expect(GoalOverview(tasks: refreshed, links: links, records: []).blockers.isEmpty)
        #expect(GoalOverview.loadByAgent(refreshed) == ["dev": 1])
    }

    @Test func separatesProvidersAndCountsCachedInputOnce() {
        let records = ["a", "a", "b"].map {
            UsageRecord(agentID: "dev", provider: $0, model: "same", inputTokens: 10, outputTokens: 2, cachedTokens: 5, estimated: $0 == "b")
        }
        let view = GoalOverview(tasks: [], links: [], records: records)
        #expect(view.tokens == 36)
        #expect(view.usage.count == 2)
        #expect(view.usage.first { $0.key.provider == "a" }?.value.records == 2)
        #expect(view.usage.first { $0.key.provider == "b" }?.value.estimated == true)
    }

    @Test func elapsedIncludesPausesAndFreezesAtCompletion() {
        let start = Date.now
        var goal = ProjectTask(projectID: UUID(), title: "Goal", status: .waiting, createdAt: start)
        #expect(GoalOverview.elapsedMinutes(goal, now: start.addingTimeInterval(-90)) == 0)
        #expect(GoalOverview.elapsedMinutes(goal, now: start.addingTimeInterval(185)) == 3)
        goal.status = .done
        goal.updatedAt = start.addingTimeInterval(125)
        #expect(GoalOverview.elapsedMinutes(goal, now: start.addingTimeInterval(500)) == 2)
    }
}

@Suite struct GoalAutomationTests {
    @Test func limitsIncludeEqualityAndIgnoreZero() {
        #expect(!GoalAutomation.reached(tokens: 100, minutes: 30, tokenLimit: 0, minuteLimit: 0))
        #expect(GoalAutomation.reached(tokens: 100, minutes: 1, tokenLimit: 100, minuteLimit: 2))
        #expect(GoalAutomation.reached(tokens: 0, minutes: 2, tokenLimit: 100, minuteLimit: 2))
        #expect(!GoalAutomation.reached(tokens: 99, minutes: 1, tokenLimit: 100, minuteLimit: 2))
    }

    @Test func selectionRespectsPoolAndAvailability() {
        let pool: Set<String> = ["a", "b", "gone"]
        let available: Set<String> = ["a", "b", "outside"]
        #expect(GoalAutomation.choose(from: pool, available: available, load: ["a": 2, "b": 1]) == "b")
        #expect(GoalAutomation.choose(from: pool, available: available, load: [:]) == "a")
        #expect(GoalAutomation.choose(from: pool, available: ["outside"], load: [:]) == nil)
    }

    @Test func onlyUnassignedQueuedChildrenOfActiveGoals() {
        var goal = ProjectTask(projectID: UUID(), title: "Goal", status: .running)
        var child = ProjectTask(projectID: goal.projectID, title: "Child", status: .queued, parentID: goal.id)
        #expect(GoalAutomation.eligible(child, under: goal))
        for status in TaskStatus.allCases where status != .queued {
            child.status = status
            #expect(!GoalAutomation.eligible(child, under: goal))
        }
        child.status = .queued
        child.assignee = "dev"
        #expect(!GoalAutomation.eligible(child, under: goal))
        child.assignee = nil
        goal.status = .review
        #expect(!GoalAutomation.eligible(child, under: goal))
    }
}
