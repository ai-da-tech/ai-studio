import Foundation
import Store
import Synchronization
import Testing
@testable import TaskSources

/// Answers by "METHOD /path" from a table, recording what was asked with its query and body.
private final class JiraRoutes: Sendable {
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

    func body(of call: String) -> [String: Any]? {
        requests.withLock { $0.last { $0.call == call }?.body }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

@Suite struct JiraTeamTests {
    let ann = TeamMember(id: "a1", name: "Ann")
    let bob = TeamMember(id: "b2", name: "Bob")

    @Test func theQueryCombinesPeopleGroupsTheTeamFieldAndUnassigned() {
        let team = PeopleTeam(name: "Dev", members: [ann, bob], groups: ["analysts \"core\""], teamField: TeamFieldMatch(value: "42"), projects: ["RD", "SHN"])
        #expect(TeamBoard.query(team) == #"(assignee in ("a1", "b2") OR assignee in membersOf("analysts \"core\"") OR "Team[Team]" = "42" OR (project in ("RD", "SHN") AND assignee is EMPTY)) AND statusCategory != Done ORDER BY updated DESC"#)
        #expect(TeamBoard.query(PeopleTeam(name: "Empty")) == nil)
        #expect(TeamBoard.query(PeopleTeam(name: "F", teamField: TeamFieldMatch(field: "Squad", value: "Core"))) == #"(Squad = "Core") AND statusCategory != Done ORDER BY updated DESC"#)
    }

    @Test func issuesAreReadPageByPage() async throws {
        let issue: (String, String, [String: Any]?) -> [String: Any] = { key, category, assignee in
            var fields: [String: Any] = [
                "summary": "Fix \(key)", "status": ["name": "In Progress", "statusCategory": ["key": category]],
                "priority": ["name": "High"], "issuetype": ["name": "Bug"], "project": ["key": "RD"],
                "updated": "2026-12-10T12:00:00.000+0300", "statuscategorychangedate": "2026-12-01T09:00:00.000+0300", "duedate": "2026-12-05",
            ]
            if let assignee { fields["assignee"] = assignee }
            return ["key": key, "fields": fields]
        }
        let routes = JiraRoutes([
            "GET /rest/api/3/search/jql": ["issues": [issue("RD-1", "indeterminate", ["accountId": "a1", "displayName": "Ann"]), issue("RD-2", "new", nil)], "isLast": true],
        ])
        let jira = try JiraTeam(site: "https://acme.atlassian.net", email: "me@acme", token: "t", transport: routes.transport)
        let issues = try await jira.issues(of: PeopleTeam(name: "Dev", members: [ann]))
        #expect(issues.map(\.key) == ["RD-1", "RD-2"])
        #expect(issues[0].assignee == ann && issues[0].phase == .inProgress && issues[0].priority == "High" && issues[0].project == "RD")
        #expect(issues[1].assignee == nil && issues[1].phase == .toDo)
        #expect(issues[0].url.absoluteString == "https://acme.atlassian.net/browse/RD-1")
        #expect(routes.query(of: "GET /rest/api/3/search/jql", "jql")?.hasPrefix(#"(assignee in ("a1"))"#) == true)

        let team = PeopleTeam(name: "Dev", members: [ann], stuckDays: 5)
        let now = try #require(JiraTeam.date("2026-12-14T12:00:00.000+0300"))
        let signals = TeamBoard.signals(of: issues[0], in: team, now: now)
        #expect(signals.stuckDays == 13 && signals.overdue && !signals.unassigned)
        #expect(TeamBoard.signals(of: issues[1], in: team, now: now).unassigned)
    }

    @Test func searchCombinesAssigneeWithIssueFields() {
        let url = URL(string: "https://acme.atlassian.net/browse/X-1")!
        let issue = TeamIssue(key: "X-1", summary: "Login", status: "In Progress", phase: .inProgress, assignee: bob, url: url)
        #expect(issue.matchesTeamSearch("BOB login x-1 progress"))
        #expect(!issue.matchesTeamSearch("Ann login"))
        #expect(issue.matchesTeamSearch(""))
        let unassigned = TeamIssue(key: "X-1", summary: "Login", status: "To Do", phase: .toDo, assignee: nil, url: url)
        #expect(!unassigned.matchesTeamSearch("Bob"))
        #expect(unassigned.matchesTeamSearch("login to do"))
    }

    @Test func lanesPutUnassignedFirstThenTheTeamThenOthers() {
        let url = URL(string: "https://acme.atlassian.net/browse/X")!
        let carl = TeamMember(id: "c3", name: "Carl")
        let issues = [
            TeamIssue(key: "X-1", summary: "", status: "To Do", phase: .toDo, assignee: bob, url: url),
            TeamIssue(key: "X-2", summary: "", status: "In Progress", phase: .inProgress, assignee: bob, url: url),
            TeamIssue(key: "X-3", summary: "", status: "To Do", phase: .toDo, assignee: nil, url: url),
            TeamIssue(key: "X-4", summary: "", status: "To Do", phase: .toDo, assignee: carl, url: url),
        ]
        let lanes = TeamBoard.lanes(issues, people: [ann, bob])
        #expect(lanes.map { $0.member?.name } == [nil, "Ann", "Bob", "Carl"])
        #expect(lanes[1].issues.isEmpty, "someone with nothing open still has a row")
        #expect(lanes[2].issues.map(\.key) == ["X-2", "X-1"] && lanes[2].inProgress == 1)
    }

    @Test func changesGoToJira() async throws {
        let routes = JiraRoutes([
            "GET /rest/api/3/issue/RD-1/transitions": ["transitions": [
                ["id": "11", "name": "Start", "to": ["name": "In Progress", "statusCategory": ["key": "indeterminate"]]],
                ["id": "31", "name": "Done", "to": ["name": "Done", "statusCategory": ["key": "done"]]],
            ]],
            "GET /rest/api/3/group/member": ["values": [["accountId": "a1", "displayName": "Ann"], ["accountId": "z9", "displayName": "Zed", "active": false]], "isLast": true],
        ])
        let jira = try JiraTeam(site: "acme.atlassian.net", email: "me@acme", token: "t", transport: routes.transport)
        let outcomes = try await jira.outcomes(of: "RD-1")
        #expect(outcomes.map(\.name) == ["Start → In Progress", "Done"] && outcomes[1].isDone)
        try await jira.move("RD-1", to: outcomes[0])
        #expect((routes.body(of: "POST /rest/api/3/issue/RD-1/transitions")?["transition"] as? [String: Any])?["id"] as? String == "11")
        try await jira.assign("RD-1", to: bob)
        #expect(routes.body(of: "PUT /rest/api/3/issue/RD-1/assignee")?["accountId"] as? String == "b2")
        try await jira.assign("RD-1", to: nil)
        #expect(routes.body(of: "PUT /rest/api/3/issue/RD-1/assignee")?["accountId"] is NSNull)
        try await jira.setPriority("RD-1", to: "Highest")
        #expect(((routes.body(of: "PUT /rest/api/3/issue/RD-1")?["fields"] as? [String: Any])?["priority"] as? [String: Any])?["name"] as? String == "Highest")
        try await jira.comment("RD-1", "**Готово**")
        #expect((routes.body(of: "POST /rest/api/3/issue/RD-1/comment")?["body"] as? [String: Any])?["type"] as? String == "doc")

        let people = await jira.people(of: PeopleTeam(name: "QA", members: [ann], groups: ["qa"]))
        #expect(people == [ann], "the group's Ann is there once, its inactive Zed left out")

        #expect(TeamBoard.sharedOutcomes([outcomes, [outcomes[1]]]) == ["Done"])
    }
}
