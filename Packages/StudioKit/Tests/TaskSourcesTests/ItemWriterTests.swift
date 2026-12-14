import AgentKit
import Foundation
import Synchronization
import Testing
@testable import TaskSources

/// Records each request and answers from a table by method and path.
private final class Recorder: Sendable {
    let requests = Mutex<[(method: String, path: String, body: Data)]>([])
    let answers: [String: Data]

    init(_ answers: [String: Any]) { self.answers = answers.mapValues { try! JSONSerialization.data(withJSONObject: $0) } }

    var transport: HTTPTransport {
        { request in
            let body = request.httpBody ?? Data()
            let method = request.httpMethod ?? "GET"
            let path = request.url!.path
            self.requests.withLock { $0.append((method, path, body)) }
            let answer = self.answers["\(method) \(path)"] ?? Data("{}".utf8)
            return (answer, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    var calls: [String] { requests.withLock { $0.map { "\($0.method) \($0.path)" } } }
    func body(_ index: Int) -> [String: Any] {
        let data = requests.withLock { $0[index].body }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

struct ItemWriterTests {
    @Test func gitHubCommentsAndClosesIssuesButOnlyCommentsOnPullRequests() async throws {
        let github = Recorder(["GET /repos/acme/app/issues/12": ["state": "open"], "GET /repos/acme/app/issues/13": ["state": "closed"]])
        let issues = GitHubWriter(api: GitHubAPI(repository: "acme/app", token: "t", transport: github.transport), closes: true)
        let close = try #require(try await issues.outcomes(of: "acme/app#12").first)
        #expect(close.id == "close")
        try await issues.report("acme/app#12", comment: "Fixed in #7.", outcome: close)
        #expect(github.calls == ["GET /repos/acme/app/issues/12", "POST /repos/acme/app/issues/12/comments", "PATCH /repos/acme/app/issues/12"])
        #expect(github.body(1)["body"] as? String == "Fixed in #7.")
        #expect(github.body(2)["state"] as? String == "closed" && github.body(2)["state_reason"] as? String == "completed")

        // A closed issue whose task is back in work opens again.
        let reopen = try #require(try await issues.outcomes(of: "acme/app#13").first)
        #expect(reopen.id == "reopen" && !reopen.isDone)
        try await issues.report("acme/app#13", comment: "", outcome: reopen)
        #expect(github.calls.last == "PATCH /repos/acme/app/issues/13")
        #expect(github.body(github.calls.count - 1)["state"] as? String == "open")

        let pulls = GitHubWriter(api: GitHubAPI(repository: "acme/app", token: "t", transport: github.transport), closes: false)
        #expect(try await pulls.outcomes(of: "acme/app#7").isEmpty)
    }

    @Test func linearOffersFinishedStatesFirstAndMovesTheIssue() async throws {
        let issue: [String: Any] = ["data": ["issue": ["id": "uuid-1", "team": ["states": ["nodes": [
            ["id": "s1", "name": "In Progress", "type": "started"],
            ["id": "s2", "name": "Canceled", "type": "canceled"],
            ["id": "s3", "name": "Done", "type": "completed"],
        ]]]]]]
        let linear = Recorder(["POST /graphql": issue])
        let writer = LinearWriter(apiKey: "k", transport: linear.transport)
        let outcomes = try await writer.outcomes(of: "ENG-4")
        #expect(outcomes.map(\.name) == ["Done", "Canceled", "In Progress"])
        #expect(outcomes.first?.isDone == true)
        try await writer.report("ENG-4", comment: "Shipped.", outcome: outcomes[0])
        let count = linear.requests.withLock { $0.count }
        let sent = (0..<count).map { (linear.body($0)["query"] as? String ?? "", linear.body($0)["variables"] as? [String: Any] ?? [:]) }.dropFirst().map { $0 }
        #expect(sent.count == 3)
        #expect(sent[1].0.contains("commentCreate") && (sent[1].1["input"] as? [String: Any])?["issueId"] as? String == "uuid-1")
        #expect(sent[2].0.contains("issueUpdate") && (sent[2].1["input"] as? [String: Any])?["stateId"] as? String == "s3")
    }

    @Test func jiraRESTCommentsInADFAndTransitions() async throws {
        let jira = Recorder(["GET /rest/api/3/issue/OPS-4/transitions": ["transitions": [
            ["id": "21", "name": "Start", "to": ["name": "In Progress", "statusCategory": ["key": "indeterminate"]]],
            ["id": "31", "name": "Done", "to": ["name": "Done", "statusCategory": ["key": "done"]]],
        ]]])
        let writer = JiraRESTWriter(site: URL(string: "https://acme.atlassian.net")!, email: "me@acme.com", token: "t", transport: jira.transport)
        let outcomes = try await writer.outcomes(of: "OPS-4")
        #expect(outcomes.map(\.name) == ["Start → In Progress", "Done"])
        #expect(outcomes.map(\.isDone) == [false, true])
        try await writer.report("OPS-4", comment: "Done.\nPR: x", outcome: outcomes[1])
        #expect(jira.calls.suffix(2) == ["POST /rest/api/3/issue/OPS-4/comment", "POST /rest/api/3/issue/OPS-4/transitions"])
        let paragraph = ((jira.body(1)["body"] as? [String: Any])?["content"] as? [[String: Any]])?.first
        #expect((paragraph?["content"] as? [[String: Any]])?.map { $0["type"] as? String } == ["text", "hardBreak", "text"])
        #expect((jira.body(2)["transition"] as? [String: Any])?["id"] as? String == "31")
    }

    @Test func jiraThroughTheServerTransitionsWithTheComment() async throws {
        let calls = Mutex<[String]>([])
        let writer = JiraMCPWriter(call: { tool, arguments in
            calls.withLock { $0.append("\(tool) \(arguments["transition_id"]?.stringValue ?? "-") \(arguments["comment"]?.stringValue ?? "-")") }
            if tool == "jira_get_transitions" {
                return ToolResult(#"[{"id":"21","name":"Start","to_status":"In Progress"},{"id":"31","name":"Close","to_status":"Готово"}]"#)
            }
            return ToolResult(#"{"issue_key":"OPS-4"}"#)
        })
        let outcomes = try await writer.outcomes(of: "OPS-4")
        #expect(outcomes.map(\.isDone) == [false, true], "a Russian Jira's Готово counts as done")
        try await writer.report("OPS-4", comment: "Сделано.", outcome: outcomes[1])
        try await writer.report("OPS-4", comment: "Only a note.", outcome: nil)
        #expect(calls.withLock { $0 } == ["jira_get_transitions - -", "jira_transition_issue 31 Сделано.", "jira_add_comment - Only a note."])
    }

    @Test func jiraRESTFindsPeopleAndReassigns() async throws {
        let jira = Recorder(["GET /rest/api/3/user/assignable/search": [
            ["accountId": "a1", "displayName": "Ann", "emailAddress": "ann@acme.com", "active": true],
            ["accountId": "a2", "displayName": "Gone", "active": false],
        ]])
        let writer = JiraRESTWriter(site: URL(string: "https://acme.atlassian.net")!, email: "me@acme.com", token: "t", transport: jira.transport)
        #expect(writer.canAssign)
        let people = try await writer.assignees(of: "OPS-4", matching: "an")
        #expect(people == [TrackerPerson(id: "a1", name: "Ann", email: "ann@acme.com")])
        try await writer.assign("OPS-4", to: people[0])
        try await writer.assign("OPS-4", to: nil)
        #expect(jira.calls.suffix(2) == ["PUT /rest/api/3/issue/OPS-4/assignee", "PUT /rest/api/3/issue/OPS-4/assignee"])
        #expect(jira.body(1)["accountId"] as? String == "a1")
        #expect(jira.body(2)["accountId"] is NSNull)
    }

    @Test func jiraListsWhatANewIssueCanBe() async throws {
        let jira = Recorder([
            "GET /rest/api/3/project/search": ["values": [["key": "SHOP", "name": "Shop"]]],
            "GET /rest/api/3/issue/createmeta/SHOP/issuetypes": ["issueTypes": [
                ["id": "10001", "name": "Task", "subtask": false], ["id": "10002", "name": "Sub-task", "subtask": true],
            ]],
            "GET /rest/api/3/user/assignable/search": [["accountId": "a1", "displayName": "Ann", "emailAddress": "ann@acme.com"]],
        ])
        let choices = try JiraChoices(site: "acme.atlassian.net", email: "me@acme.com", token: "t", transport: jira.transport)
        #expect(try await choices.projects(matching: "sh") == [TrackerProject(id: "SHOP", name: "Shop")])
        #expect(try await choices.issueTypes(in: "SHOP").map(\.name) == ["Task"], "sub-tasks need a parent")
        #expect(try await choices.assignees(in: "SHOP", matching: "ann") == [TrackerPerson(id: "a1", name: "Ann", email: "ann@acme.com")])
    }

    /// A site in Russian names its types “Эпик”, “Задача”: the plain one is the first type on the level of
    /// tasks, never the epic listed before it.
    @Test func jiraPutsThePlainTypeFirstWhateverItsName() async throws {
        let jira = Recorder([
            "GET /rest/api/3/issue/createmeta/ARM/issuetypes": ["issueTypes": [
                ["id": "10000", "name": "Эпик", "subtask": false, "hierarchyLevel": 1, "untranslatedName": "Epic"],
                ["id": "10007", "name": "Задача", "subtask": false, "hierarchyLevel": 0],
                ["id": "10011", "name": "Баг", "subtask": false, "hierarchyLevel": 0],
                ["id": "10021", "name": "Подзадача", "subtask": true, "hierarchyLevel": -1],
            ]],
        ])
        let choices = try JiraChoices(site: "acme.atlassian.net", email: "me@acme.com", token: "t", transport: jira.transport)
        #expect(try await choices.issueTypes(in: "ARM").map(\.name) == ["Задача", "Эпик", "Баг"])
    }

    /// As TP has them on a Russian site: Jira's Story first, translated, and the site's own Task after it.
    @Test func aTaskIsPreferredToAStoryThatComesFirst() {
        let types: [[String: Any]] = [
            ["id": "10000", "name": "Эпик", "untranslatedName": "Epic", "hierarchyLevel": 1, "subtask": false],
            ["id": "10001", "name": "История", "untranslatedName": "Story", "hierarchyLevel": 0, "subtask": false],
            ["id": "10007", "name": "Задача", "untranslatedName": "Задача", "hierarchyLevel": 0, "subtask": false],
        ]
        #expect(JiraChoices.plainType(in: types)?["id"] as? String == "10007")
        #expect(JiraChoices.plainType(in: [types[1], ["id": "3", "name": "Tâche", "untranslatedName": "Task", "hierarchyLevel": 0]])?["id"] as? String == "3")
    }

    @Test func jiraThroughTheServerFindsPeopleAndReassigns() async throws {
        let calls = Mutex<[String]>([])
        let writer = JiraMCPWriter(call: { tool, arguments in
            calls.withLock { $0.append("\(tool) \(arguments["query"]?.stringValue ?? arguments["account_id"]?.stringValue ?? "-")") }
            if tool == "jira_find_assignable_users" {
                return ToolResult(#"{"issue_key":"OPS-4","users":[{"account_id":"a1","display_name":"Ann","email":"ann@acme.com"}]}"#)
            }
            return ToolResult(#"{"issue_key":"OPS-4"}"#)
        })
        let people = try await writer.assignees(of: "OPS-4", matching: "an")
        #expect(people.map(\.id) == ["a1"])
        try await writer.assign("OPS-4", to: people[0])
        try await writer.assign("OPS-4", to: nil)
        #expect(calls.withLock { $0 } == ["jira_find_assignable_users an", "jira_assign_issue a1", "jira_assign_issue "])
    }

    @Test func trackersWithoutAssigningSaySo() async throws {
        // Merge requests to review are the author's: they aren't given to anyone from here.
        let writer = GitLabWriter(api: try GitLabAPI(server: "gitlab.com", project: "o/r", token: nil, transport: Recorder([:]).transport), isIssues: false)
        #expect(!writer.canAssign)
        await #expect(throws: TaskSourceError.self) { try await writer.assign("o/r!1", to: nil) }
    }
}
