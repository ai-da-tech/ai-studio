import Foundation
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

/// A tracker that answers each request through a function of it; keeps what was asked, with the bodies.
private final class Answering: Sendable {
    let answer: Mutex<@Sendable (URLRequest) -> (Int, Any)>
    let asked = Mutex<[URLRequest]>([])

    init(_ answer: @escaping @Sendable (URLRequest) -> (Int, Any)) {
        self.answer = Mutex(answer)
    }

    func answer(with answer: @escaping @Sendable (URLRequest) -> (Int, Any)) {
        self.answer.withLock { $0 = answer }
    }

    var transport: HTTPTransport {
        { request in
            self.asked.withLock { $0.append(request) }
            let (status, json) = self.answer.withLock { $0 }(request)
            return (try JSONSerialization.data(withJSONObject: json), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    var requests: [(method: String, path: String, query: String?, body: [String: Any])] {
        asked.withLock { $0 }.map { request in
            (request.httpMethod ?? "GET", request.url!.path(), request.url!.query(percentEncoded: false),
             request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:])
        }
    }
}

/// A board's item node as GitHub's GraphQL gives it.
private func boardNode(_ id: String, number: Int, pullRequest: Bool, state: String, status: String = "Todo") -> [String: Any] {
    var content: [String: Any] = ["__typename": pullRequest ? "PullRequest" : "Issue", "number": number, "title": "Item \(number)", "body": "",
                                  "url": "https://github.com/acme/app/\(pullRequest ? "pull" : "issues")/\(number)",
                                  "repository": ["nameWithOwner": "acme/app"], "assignees": ["nodes": []], "labels": ["nodes": []]]
    content[pullRequest ? "prState" : "state"] = state
    return ["id": id, "isArchived": false, "fieldValueByName": ["name": status], "content": content]
}

private func boardPage(_ nodes: [[String: Any]], more: Bool) -> [String: Any] {
    ["data": ["organization": ["projectV2": ["items": ["pageInfo": ["hasNextPage": more, "endCursor": more ? "next" as Any : NSNull()], "nodes": nodes]]]]]
}

@Suite struct TrackerEdgeTests {
    @Test func boardQueryAliasesThePullRequestsState() async throws {
        let content = GitHubProjectAPI.content
        #expect(content.contains("... on PullRequest { number title body url prState: state "))
        #expect(content.contains("... on Issue { number title body url state "))

        let github = Answering { _ in
            (200, boardPage([boardNode("I1", number: 1, pullRequest: false, state: "OPEN"),
                             boardNode("P2", number: 2, pullRequest: true, state: "MERGED"),
                             boardNode("P3", number: 3, pullRequest: true, state: "OPEN", status: "In review")], more: false))
        }
        let api = GitHubProjectAPI(owner: "acme", number: 4, token: "t", transport: github.transport)
        let (items, truncated) = try await api.items()
        #expect(!truncated)
        #expect(items.map(\.state) == ["OPEN", "MERGED", "OPEN"])
        #expect(items.map(\.isPullRequest) == [false, true, true])
        let query = try #require(github.requests.first?.body["query"] as? String)
        #expect(query.contains("prState: state"))

        let reader = GitHubProjectItems(api: api, labels: [], assignee: nil)
        #expect(try await reader.open().map(\.reference) == ["acme/app#1", "acme/app#3"])
        let merged = try #require(try await reader.current("acme/app#2"))
        #expect(!merged.isOpen && merged.phase == .done)
    }

    @Test func anItemPastTheBoardsFirstPagesIsntTakenForClosed() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/trackers-\(UUID().uuidString)"))
        let github = Answering { _ in (200, boardPage([boardNode("I7", number: 7, pullRequest: false, state: "OPEN")], more: false)) }
        let vault = MemoryVault()
        try vault.save("t", as: TaskSourceSync.gitHubTokenAccount)
        let source = TaskSourceConfig(kind: .githubProject(owner: "acme", number: 4))
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, transport: github.transport)
        }
        #expect(try await sync().created.count == 1)

        // The board grew past 500 items and #7 is beyond them: the task stays.
        github.answer { _ in (200, boardPage([boardNode("I8", number: 8, pullRequest: false, state: "OPEN", status: "Done")], more: true)) }
        #expect(try await sync().closed == 0)
        let reader = GitHubProjectItems(api: GitHubProjectAPI(owner: "acme", number: 4, token: "t", transport: github.transport), labels: [], assignee: nil)
        #expect(try await reader.current("acme/app#7")?.isOpen == true)
        #expect(github.requests.count(where: { ($0.body["variables"] as? [String: Any])?["after"] != nil }) >= 4)

        // The whole board read and #7 not on it: it is gone.
        github.answer { _ in (200, boardPage([], more: false)) }
        #expect(try await reader.current("acme/app#7") == nil)
        #expect(try await sync().closed == 1)
    }

    @Test func openProjectWithoutAProjectReadsTheGlobalCollection() async throws {
        let server = Answering { request in
            request.url!.path() == "/api/v3/work_packages"
                ? (200, ["_embedded": ["elements": [["id": 12, "subject": "Fix login", "_links": ["status": ["title": "New"]]]]]])
                : (404, ["message": "Not Found"])
        }
        let api = try OpenProjectAPI(server: "https://op.acme.com", project: " ", key: "k", transport: server.transport)
        let items = try await OpenProjectWorkPackages(api: api, labels: [], assignee: "me").open()
        #expect(items.map(\.reference) == ["#12"])
        let asked = try #require(server.requests.first)
        #expect(asked.path == "/api/v3/work_packages")
        let query = try #require(asked.query)
        #expect(query.contains("pageSize=200") && query.contains("sortBy=") && query.contains(#""assignee""#) && query.contains(#""status""#))
        #expect(OpenProjectWorkPackages.id("#12") == 12)

        let named = try OpenProjectAPI(server: "https://op.acme.com", project: "demo", key: "k", transport: server.transport)
        #expect(named.workPackagesPath == "projects/demo/work_packages")
    }

    @Test func redmineWithoutAProjectTakesTheIssuesOwnForItsMembers() async throws {
        let server = Answering { request in
            switch request.url!.path() {
            case "/issues/5.json": (200, ["issue": ["id": 5, "project": ["id": 3, "name": "Ops"], "status": ["id": 1, "name": "New"]]])
            case "/projects/3/memberships.json": (200, ["memberships": [["user": ["id": 7, "name": "Ann"]]]])
            case "/issues.json": (200, ["issues": []])
            default: (404, ["message": "Not Found"])
            }
        }
        let api = try RedmineAPI(server: "https://rm.acme.com", project: "", key: "k", transport: server.transport)
        #expect(try await RedmineWriter(api: api).assignees(of: "#5", matching: "").map(\.id) == ["7"])
        #expect(server.requests.map(\.path) == ["/issues/5.json", "/projects/3/memberships.json"])
        _ = try await RedmineIssues(api: api, labels: [], assignee: nil).open()
        #expect(server.requests.last?.query?.contains("project_id") == false)
    }

    @Test func redmineOffersOnlyTheStatusesItsWorkflowAllows() async throws {
        let server = Answering { request in
            switch (request.url!.path(), request.url!.query(percentEncoded: false)) {
            case ("/issues/5.json", "include=allowed_statuses"):
                (200, ["issue": ["id": 5, "allowed_statuses": [["id": 1, "name": "New", "is_closed": false], ["id": 5, "name": "Closed", "is_closed": true]]]])
            case ("/issue_statuses.json", _):
                (200, ["issue_statuses": [["id": 1, "name": "New"], ["id": 2, "name": "In Progress"], ["id": 5, "name": "Closed", "is_closed": true]]])
            default: (404, ["message": "Not Found"])
            }
        }
        let writer = RedmineWriter(api: try RedmineAPI(server: "https://rm.acme.com", project: "ops", key: "k", transport: server.transport))
        let outcomes = try await writer.outcomes(of: "ops#5")
        #expect(outcomes.map(\.id) == ["1", "5"] && outcomes.map(\.isDone) == [false, true])

        // An older server says nothing of them: every status.
        server.answer { request in
            switch request.url!.path() {
            case "/issues/5.json": (200, ["issue": ["id": 5]])
            case "/issue_statuses.json": (200, ["issue_statuses": [["id": 1, "name": "New"], ["id": 2, "name": "In Progress"]]])
            default: (404, ["message": "Not Found"])
            }
        }
        #expect(try await writer.outcomes(of: "ops#5").map(\.name) == ["New", "In Progress"])
    }

    @Test func redmineSaysSoWhenItsWorkflowIgnoredTheStatus() async throws {
        let server = Answering { request in
            request.httpMethod == "PUT" ? (200, [String: Any]()) : (200, ["issue": ["id": 5, "status": ["id": 1, "name": "New"]]])
        }
        let writer = RedmineWriter(api: try RedmineAPI(server: "https://rm.acme.com", project: "ops", key: "k", transport: server.transport))
        await #expect(throws: TaskSourceError("Redmine didn’t move issue #5 to “Closed”: its workflow doesn’t allow it for this user; it is still “New”.")) {
            try await writer.report("ops#5", comment: "Done.", outcome: TrackerOutcome(id: "5", name: "Closed", isDone: true))
        }
        let put = try #require(server.requests.first { $0.method == "PUT" })
        #expect((put.body["issue"] as? [String: Any])?["status_id"] as? Int == 5)

        server.answer { request in
            request.httpMethod == "PUT" ? (200, [String: Any]()) : (200, ["issue": ["id": 5, "status": ["id": 5, "name": "Closed"]]])
        }
        try await writer.report("ops#5", comment: "", outcome: TrackerOutcome(id: "5", name: "Closed", isDone: true))
        // A note alone isn't checked.
        let before = server.requests.count
        try await writer.report("ops#5", comment: "Note", outcome: nil)
        #expect(server.requests.count == before + 1)
    }
}
