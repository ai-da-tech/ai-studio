import AgentKit
import Foundation
import Store
import Synchronization
import Testing
@testable import TaskSources

/// A tracker that remembers what was changed in it.
private final class FakeTeamTracker: TeamTracker, @unchecked Sendable {
    let issues: [TeamIssue]
    let team: [TeamMember]
    let changes = Mutex<[String]>([])

    init(issues: [TeamIssue], team: [TeamMember]) {
        self.issues = issues
        self.team = team
    }

    var trackerName: String { "Jira" }
    var hasGroups: Bool { true }
    var hasTeamField: Bool { true }
    var hasPriorities: Bool { true }
    var canAssign: Bool { true }
    func issues(of team: PeopleTeam, limit: Int) async throws -> [TeamIssue] { issues }
    func people(matching query: String, projects: [String], known: [TeamMember]) async throws -> [TeamMember] { [] }
    func recentPeople(in projects: [String]) async throws -> [TeamMember] { [] }
    func groups(matching query: String) async throws -> [String] { [] }
    func people(of team: PeopleTeam) async -> [TeamMember] { self.team }
    func outcomes(of key: String) async throws -> [TrackerOutcome] {
        [TrackerOutcome(id: "21", name: "In Progress", isDone: false), TrackerOutcome(id: "31", name: "Done", isDone: true)]
    }
    func move(_ key: String, to outcome: TrackerOutcome) async throws { changes.withLock { $0.append("move \(key) \(outcome.id)") } }
    func assign(_ key: String, to person: TeamMember?) async throws { changes.withLock { $0.append("assign \(key) \(person?.id ?? "-")") } }
    func priorities() async throws -> [String] { [] }
    func setPriority(_ key: String, to name: String) async throws {}
    func comment(_ key: String, _ markdown: String) async throws {}
    func item(_ key: String) async throws -> SourceItem? { nil }
}

@Suite struct TeamToolsTests {
    let anna = TeamMember(id: "a1", name: "Anna Petrova", email: "anna@acme.com")
    let boris = TeamMember(id: "b2", name: "Boris Ivanov", email: "boris@acme.com")
    let team = PeopleTeam(name: "Backend", stuckDays: 5, workLimit: 1)
    let now = ISO8601DateFormatter().date(from: "2026-12-15T09:00:00Z")!
    var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    func issue(_ key: String, _ phase: TrackerPhase, _ who: TeamMember?, since days: Int? = nil, due: Int? = nil) -> TeamIssue {
        TeamIssue(key: key, summary: "Issue \(key)", status: phase == .inProgress ? "In Progress" : "To Do", phase: phase, assignee: who,
                  priority: "High", project: "OPS", updated: now, phaseSince: days.map { now.addingTimeInterval(-Double($0) * 86_400) },
                  due: due.map { now.addingTimeInterval(Double($0) * 86_400) }, url: URL(string: "https://acme.atlassian.net/browse/\(key)")!)
    }

    var issues: [TeamIssue] {
        [issue("OPS-1", .inProgress, anna, since: 9), issue("OPS-2", .inProgress, anna, since: 1),
         issue("OPS-3", .toDo, boris, due: -2), issue("OPS-4", .toDo, nil)]
    }

    @Test func theBoardSaysWhatNeedsALook() {
        let all = TeamTools.report(issues, people: [anna, boris], team: team, tracker: "Jira", view: "everything", now: now, calendar: calendar)
        #expect(all.hasPrefix("Team “Backend” in Jira: 4 open — 2 in progress, 2 to do. Needs a look: 1 stuck (in progress 5+ days), 1 overdue, 1 unassigned, 1 person over the limit of 1 in progress."))
        #expect(all.contains("Anna Petrova — 2 in progress (over the limit of 1), 0 to do:\n- OPS-1 Issue OPS-1 [In Progress] · High · stuck 9 days"))
        #expect(all.contains("- OPS-3 Issue OPS-3 [To Do] · High · due 2026-12-13 · overdue"))

        let load = TeamTools.report(issues, people: [anna, boris], team: team, tracker: "Jira", view: "workload", now: now, calendar: calendar)
        #expect(load.hasSuffix("Anna Petrova — 2 in progress (over the limit of 1), 0 to do\nBoris Ivanov — 0 in progress, 1 to do"))

        let stuck = TeamTools.report(issues, people: [anna, boris], team: team, tracker: "Jira", view: "stuck", now: now, calendar: calendar)
        #expect(stuck.contains("OPS-1") && stuck.contains("OPS-3") && !stuck.contains("OPS-2") && !stuck.contains("OPS-4"))
        #expect(stuck.contains("stuck 9 days · Anna Petrova"))

        let nobody = TeamTools.report(issues, people: [anna, boris], team: team, tracker: "Jira", view: "unassigned", now: now, calendar: calendar)
        #expect(nobody.hasSuffix("- OPS-4 Issue OPS-4 [To Do] · High · unassigned"))
    }

    @Test func changesGoToTheTracker() async throws {
        let tracker = FakeTeamTracker(issues: issues, team: [anna, boris])
        let tools = TeamTools.tools(teams: [team], tracker: { _ in tracker })
        #expect(tools.map(\.spec.name) == ["team_board", "team_assign", "team_transition"])
        #expect(tools.map(\.spec.risk) == [.read, .external, .external])
        #expect(tools.dropFirst().allSatisfy { $0.spec.alwaysAsks })

        let assign = tools[1], move = tools[2]
        #expect(try await assign.call(.object(["key": .string("OPS-4"), "person": .string("boris@acme.com")])).content == "OPS-4 is now Boris Ivanov’s.")
        #expect(try await assign.call(.object(["key": .string("OPS-1"), "person": .string("nobody")])).content == "OPS-1 now has nobody.")
        let unknown = try await assign.call(.object(["key": .string("OPS-1"), "person": .string("Clara")]))
        #expect(unknown.isError)
        #expect(try await move.call(.object(["key": .string("OPS-4"), "to": .string("in progress")])).content == "OPS-4 moved: In Progress.")
        let nowhere = try await move.call(.object(["key": .string("OPS-4"), "to": .string("Review")]))
        #expect(nowhere.isError && nowhere.content.hasSuffix("Its moves: In Progress, Done."))
        #expect(tracker.changes.withLock { $0 } == ["assign OPS-4 b2", "assign OPS-1 -", "move OPS-4 21"])

        let board = try await tools[0].call(.object(["view": .string("workload")]))
        #expect(board.content.contains("Boris Ivanov — 0 in progress, 1 to do"))
    }

    @Test func withSeveralTeamsOneIsNamed() async throws {
        let other = PeopleTeam(name: "QA")
        let tools = TeamTools.tools(teams: [team, other], tracker: { _ in FakeTeamTracker(issues: [], team: []) })
        let unnamed = try await tools[0].call(.object([:]))
        #expect(unnamed.isError && unnamed.content == "Say which team: “Backend”, “QA”.")
        #expect(try await tools[0].call(.object(["team": .string("qa")])).content.hasPrefix("Team “QA” in Jira: 0 open"))
        #expect(TeamTools.tools(teams: [], tracker: { _ in FakeTeamTracker(issues: [], team: []) }).isEmpty)
    }
}
