import Foundation
import Store
import Synchronization
import Testing
@testable import TaskSources

/// Answers by "METHOD /path", recording the queries and bodies asked.
private final class FlowRoutes: Sendable {
    let requests = Mutex<[(call: String, url: URL, body: Data)]>([])
    let answers: [String: Data]

    init(_ answers: [String: Any]) { self.answers = answers.mapValues { try! JSONSerialization.data(withJSONObject: $0) } }

    var transport: HTTPTransport {
        { request in
            let call = "\(request.httpMethod ?? "GET") \(request.url!.path(percentEncoded: true))"
            self.requests.withLock { $0.append((call, request.url!, request.httpBody ?? Data())) }
            return (self.answers[call] ?? Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func query(of call: String, _ name: String) -> String? {
        requests.withLock { $0.last { $0.call == call } }.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
    }

    func bodies(of call: String) -> [[String: Any]] {
        requests.withLock { $0.filter { $0.call == call }.map(\.body) }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

@Suite struct TeamFlowTests {
    let url = URL(string: "https://acme.atlassian.net/browse/RD-1")!
    let analysts = PeopleTeam(name: "Analysts", projects: ["RD"], waitStatuses: ["Ready for Analysis"], workStatuses: ["Analysis"])
    let developers = PeopleTeam(name: "Developers", projects: ["RD", "SHN"], waitStatuses: ["Ready for Dev"], workStatuses: ["In Progress"])
    let qa = PeopleTeam(name: "QA", waitStatuses: ["Ready for QA"], workStatuses: ["Testing"])
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func day(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    func issue(_ key: String, _ status: String) -> TeamIssue {
        TeamIssue(key: key, summary: "Do \(key)", status: status, phase: .inProgress, assignee: nil, url: url)
    }

    @Test func queriesNameTheStatusesAndProjects() {
        #expect(TeamFlow.query([analysts, developers, qa, PeopleTeam(name: "Outside")])
                == #"status in ("Ready for Analysis", "Analysis", "Ready for Dev", "In Progress", "Ready for QA", "Testing") AND project in ("RD", "SHN") AND statusCategory != Done ORDER BY updated DESC"#)
        #expect(TeamFlow.query([PeopleTeam(name: "None")]) == nil)
        #expect(TeamFlow.leftQuery(qa, of: [qa]) == #"status was in ("Ready for QA", "Testing") after -14d AND status not in ("Ready for QA", "Testing")"#)
    }

    @Test func anIssueEntersAStageFromOutsideIt() {
        let changes = [StatusChange(date: day(10), from: "Analysis", to: "Ready for Dev"), StatusChange(date: day(6), from: "Ready for Dev", to: "In Progress"),
                       StatusChange(date: day(4), from: "In Progress", to: "Ready for QA"), StatusChange(date: day(3), from: "Ready for QA", to: "In Progress")]
        // Back from QA to development: that is when it came to the developers again.
        #expect(TeamFlow.entered(["Ready for Dev", "In Progress"], changes: changes, created: day(30)) == day(3))
        // Made in the stage: since its creation.
        #expect(TeamFlow.entered(["Ready for Analysis"], changes: [], created: day(30)) == day(30))
    }

    @Test func issuesGoToTheirTeamsAndTheQueueIsFound() {
        let reading = TeamFlow.reading([
            (issue("RD-1", "Ready for Dev"), [StatusChange(date: day(2), from: "Analysis", to: "Ready for Dev")], day(20)),
            (issue("RD-2", "ready for dev"), [StatusChange(date: day(8), from: "Analysis", to: "Ready for Dev")], day(20)),
            (issue("RD-3", "In Progress"), [], day(5)),
            (issue("RD-4", "Ready for QA"), [StatusChange(date: day(1), from: "In Progress", to: "Ready for QA")], day(20)),
            (issue("RD-5", "Somewhere else"), [], day(1)),
        ], teams: [analysts, developers, qa], left: [developers.id: 2, qa.id: 14])
        #expect(reading.stages.map(\.team.name) == ["Analysts", "Developers", "QA"])
        let dev = reading.stages[1]
        #expect(dev.waiting.map(\.issue.key) == ["RD-2", "RD-1"])
        #expect(dev.working.map(\.issue.key) == ["RD-3"])
        #expect(dev.waiting.first?.days(now: now) == 8)
        // Two waiting at one a week: two weeks; QA clears its one in a day.
        #expect(dev.daysToClear(over: 14) == 14)
        #expect(reading.stages[2].daysToClear(over: 14) == 1)
        #expect(reading.stages[0].daysToClear(over: 14) == nil)
        #expect(reading.bottleneck(now: now)?.team.name == "Developers")
    }

    @Test func aStageThatPassesNothingOnIsTheBottleneck() {
        let reading = TeamFlow.reading([(issue("RD-1", "Ready for QA"), [], day(1)), (issue("RD-2", "Ready for Dev"), [], day(1)),
                                        (issue("RD-3", "Ready for Dev"), [], day(1))],
                                       teams: [developers, qa], left: [developers.id: 1, qa.id: 0])
        #expect(reading.stages[1].daysToClear(over: 14)?.isInfinite == true)
        #expect(reading.bottleneck(now: now)?.team.name == "QA")
        let report = TeamTools.flowReport(reading, tracker: "Jira", now: now)
        #expect(report.contains("2. QA — 1 waiting (longest 1 days: RD-1), 0 in work, 0 passed on, nothing passed on, the queue doesn't move"))
        #expect(report.contains("The queue builds up at “QA”"))
    }

    @Test func sprintsAreTheOpenOnesWithTheirProgress() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let done = TeamIssue(key: "RD-1", summary: "A", status: "Done", phase: .done, assignee: nil, url: url)
        let doing = TeamIssue(key: "RD-2", summary: "B", status: "In Progress", phase: .inProgress, assignee: nil, url: url)
        let waiting = TeamIssue(key: "RD-3", summary: "C", status: "To Do", phase: .toDo, assignee: nil, url: url)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let active: [String: Any] = ["id": 7, "name": "Sprint 7", "state": "active", "goal": " Release ",
                                     "startDate": formatter.string(from: day(9)), "endDate": formatter.string(from: day(-1))]
        let closed: [String: Any] = ["id": 6, "name": "Sprint 6", "state": "closed"]
        let sprints = TeamSprints.sprints([(done, [closed, active]), (doing, [active]), (waiting, [active]), (doing, [closed])])
        #expect(sprints.map(\.name) == ["Sprint 7"])
        #expect(sprints[0].issues.count == 3 && sprints[0].goal == "Release")
        let progress = TeamSprints.progress(of: sprints[0], now: now, calendar: calendar)
        #expect(progress.done == 1 && progress.inProgress == 1 && progress.toDo == 1 && progress.daysLeft == 1)
        // 90 % of the time gone, a third done, one not started a day before the end.
        #expect(progress.behind)
        let report = TeamTools.sprintReport(sprints, team: developers, tracker: "Jira", now: now, calendar: calendar)
        #expect(report.contains("Sprint “Sprint 7” (ends "))
        #expect(report.contains("1 of 3 done, 1 in progress, 1 not started; 90% of its time gone — behind."))
        #expect(report.contains("- RD-2 B [In Progress] · unassigned") && !report.contains("RD-1 A"))
    }

    @Test func teamsSavedBeforeTheFlowStillRead() throws {
        let old = #"{"id":"7E4A0000-0000-0000-0000-000000000001","name":"Dev","members":[],"groups":[],"projects":[],"stuckDays":5,"workLimit":3}"#
        let team = try JSONDecoder().decode(PeopleTeam.self, from: Data(old.utf8))
        #expect(team.name == "Dev" && team.waitStatuses.isEmpty && !team.isInFlow)
        let again = try JSONDecoder().decode(PeopleTeam.self, from: JSONEncoder().encode(qa))
        #expect(again == qa)
    }

    @Test func jiraReadsTheFlowWithHistoriesAndCountsWhatLeft() async throws {
        let routes = FlowRoutes([
            "GET /rest/api/3/search/jql": ["isLast": true, "issues": [[
                "key": "RD-1",
                "fields": ["summary": "Fix", "status": ["name": "Ready for QA", "statusCategory": ["key": "indeterminate"]], "project": ["key": "RD"],
                           "created": "2026-12-01T09:00:00.000+0000"],
                "changelog": ["histories": [["created": "2026-12-10T09:00:00.000+0000",
                                             "items": [["field": "status", "fromString": "In Progress", "toString": "Ready for QA"], ["field": "assignee"]]]]],
            ]]],
            "POST /rest/api/3/search/approximate-count": ["count": 3],
        ])
        let jira = try JiraTeam(site: "https://acme.atlassian.net", email: "me@acme", token: "t", transport: routes.transport)
        let reading = try await jira.flow([developers, qa])
        #expect(routes.query(of: "GET /rest/api/3/search/jql", "expand") == "changelog")
        #expect(reading.stages[1].waiting.map(\.issue.key) == ["RD-1"])
        #expect(reading.stages[1].waiting.first?.since == JiraTeam.date("2026-12-10T09:00:00.000+0000"))
        #expect(reading.stages.map(\.left) == [3, 3])
        #expect(routes.bodies(of: "POST /rest/api/3/search/approximate-count").count == 2)
    }

    @Test func jiraFindsItsSprintField() async throws {
        let routes = FlowRoutes([
            "GET /rest/api/3/field": [["id": "summary"], ["id": "customfield_10020", "schema": ["custom": "com.pyxis.greenhopper.jira:gh-sprint"]]],
            "GET /rest/api/3/search/jql": ["isLast": true, "issues": [[
                "key": "RD-2",
                "fields": ["summary": "Build", "status": ["name": "In Progress", "statusCategory": ["key": "indeterminate"]],
                           "customfield_10020": [["id": 9, "name": "Sprint 9", "state": "active", "endDate": "2026-12-20T09:00:00.000Z"]]],
            ]]],
        ])
        let jira = try JiraTeam(site: "https://acme.atlassian.net", email: "me@acme", token: "t", transport: routes.transport)
        let sprints = try await jira.sprints(of: PeopleTeam(name: "Dev", members: [TeamMember(id: "a1", name: "Ann")]))
        #expect(sprints.map(\.name) == ["Sprint 9"] && sprints[0].end != nil)
        #expect(routes.query(of: "GET /rest/api/3/search/jql", "jql") == #"(assignee in ("a1")) AND sprint in openSprints() ORDER BY updated DESC"#)
        #expect(routes.query(of: "GET /rest/api/3/search/jql", "fields")?.hasSuffix(",customfield_10020") == true)
    }
}
