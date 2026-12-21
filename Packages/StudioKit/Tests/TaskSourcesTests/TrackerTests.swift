import Foundation
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

/// A server that answers by path, from a table the test changes as it goes; it keeps what was asked.
private final class FakeServer: Sendable {
    /// Path (with the query for GET) → status and JSON.
    let routes = Mutex<[String: (Int, Data)]>([:])
    let asked = Mutex<[URLRequest]>([])

    func on(_ path: String, _ json: Any, status: Int = 200) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        routes.withLock { $0[path] = (status, data) }
    }

    var transport: HTTPTransport {
        { request in
            self.asked.withLock { $0.append(request) }
            let url = request.url!
            let found = self.routes.withLock { $0[url.path] }
            let (status, data) = found ?? (404, Data(#"{"message":"Not Found"}"#.utf8))
            return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// The body of the request that listed the items: the sync's first, before it reads their comments.
    func lastBody() -> [String: Any] {
        let body = asked.withLock { $0.first?.httpBody } ?? Data()
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }
}

private func project(_ database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/trackers-\(UUID().uuidString)"))
}

@Suite struct TrackerTests {
    @Test func pullRequestsWithChangesAskedCarryTheReviewersWords() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let github = FakeServer()
        github.on("/search/issues", ["items": [["number": 7, "title": "Add cache", "body": "Caches the list.", "html_url": "https://github.com/acme/app/pull/7"]]])
        github.on("/repos/acme/app/pulls/7/reviews", [["state": "CHANGES_REQUESTED", "body": "Expire the cache.", "user": ["login": "ann"]]])
        github.on("/repos/acme/app/pulls/7/comments", [["body": "Use a constant here.", "path": "Cache.swift", "line": 12, "user": ["login": "ann"]]])
        let source = TaskSourceConfig(kind: .githubPullRequests(repository: "acme/app", waitingFor: .changes), labels: ["ai"])
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: MemoryVault(), transport: github.transport)
        }

        let first = try await sync()
        let task = try #require(first.created.first)
        #expect(task.title == "Address review: Add cache")
        #expect(task.details.contains("- @ann: Expire the cache.\n- @ann on Cache.swift:12: Use a constant here."))
        #expect(task.details.hasSuffix("GitHub pull request: https://github.com/acme/app/pull/7"))
        let query = try #require(github.asked.withLock { $0.first?.url?.query(percentEncoded: false) })
        #expect(query.contains("repo:acme/app is:pr is:open review:changes_requested label:\"ai\""))

        // Approved after the fixes: the search no longer finds it, and its reviews say so.
        github.on("/search/issues", ["items": []])
        github.on("/repos/acme/app/pulls/7", ["number": 7, "title": "Add cache", "state": "open", "html_url": "https://github.com/acme/app/pull/7"])
        github.on("/repos/acme/app/pulls/7/reviews", [
            ["state": "CHANGES_REQUESTED", "user": ["login": "ann"]], ["state": "APPROVED", "user": ["login": "ann"]],
        ])
        #expect(try await sync().closed == 0)
    }

    @Test func pullRequestsToReviewLeaveDraftsAndApprovedOnesOut() async throws {
        let github = FakeServer()
        github.on("/search/issues", ["items": [["number": 3, "title": "Speed up", "body": "", "html_url": "u3"]]])
        let reader = GitHubPullRequests(api: GitHubAPI(repository: "acme/app", token: "t", transport: github.transport), waitingFor: .review, labels: [], assignee: "bob")
        let items = try await reader.open()
        #expect(items.map(\.title) == ["Review: Speed up"])
        let query = try #require(github.asked.withLock { $0.first?.url?.query(percentEncoded: false) })
        #expect(query.contains("draft:false -review:approved review-requested:bob"))
    }

    @Test func aFailingWorkflowIsATaskUntilItPasses() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let github = FakeServer()
        github.on("/repos/acme/app", ["default_branch": "main"])
        github.on("/repos/acme/app/actions/runs", ["workflow_runs": [
            ["id": 91, "workflow_id": 5, "name": "Tests", "conclusion": "failure", "html_url": "https://github.com/acme/app/actions/runs/91",
             "head_sha": "abcdef123", "head_commit": ["message": "Speed up parsing\n\nDetails"]],
            ["id": 90, "workflow_id": 5, "name": "Tests", "conclusion": "success"],
            ["id": 89, "workflow_id": 6, "name": "Lint", "conclusion": "success"],
        ]])
        github.on("/repos/acme/app/actions/runs/91/jobs", ["jobs": [
            ["name": "unit", "conclusion": "failure", "steps": [["name": "swift test", "conclusion": "failure"], ["name": "checkout", "conclusion": "success"]]],
            ["name": "ui", "conclusion": "success"],
        ]])
        let source = TaskSourceConfig(kind: .githubFailingCI(repository: "acme/app", branch: ""))
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: MemoryVault(), transport: github.transport)
        }
        let first = try await sync()
        let task = try #require(first.created.first)
        #expect(first.created.count == 1)
        #expect(task.title == "CI failed: Tests on main")
        #expect(task.details.contains("Commit abcdef1: Speed up parsing"))
        #expect(task.details.contains("- unit: swift test"))
        #expect(task.source.url?.absoluteString == "https://github.com/acme/app/actions/runs/91")

        github.on("/repos/acme/app/actions/runs", ["workflow_runs": [["id": 92, "workflow_id": 5, "name": "Tests", "conclusion": "success"]]])
        github.on("/repos/acme/app/actions/workflows/5/runs", ["workflow_runs": [["id": 92, "workflow_id": 5, "name": "Tests", "conclusion": "success", "html_url": "r92"]]])
        #expect(try await sync().closed == 0)
    }

    @Test func linearIssuesComeByTeamAndLeaveWhenCompleted() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let linear = FakeServer()
        linear.on("/graphql", ["data": ["issues": ["nodes": [
            ["identifier": "ENG-12", "title": "Slow search", "description": "It takes 5 s.", "url": "https://linear.app/acme/issue/ENG-12", "state": ["type": "started"]],
        ]]]])
        let vault = MemoryVault()
        try vault.save("lin_key", as: TaskSourceSync.linearKeyAccount)
        let source = TaskSourceConfig(kind: .linear(team: "ENG"), labels: ["ai"], assignee: "me")
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, transport: linear.transport)
        }
        let task = try #require(try await sync().created.first)
        #expect(task.title == "Slow search" && task.source.label == "ENG-12")
        #expect(task.details == "It takes 5 s.\n\nLinear issue ENG-12: https://linear.app/acme/issue/ENG-12")
        let request = try #require(linear.asked.withLock { $0.first })
        #expect(request.value(forHTTPHeaderField: "Authorization") == "lin_key")
        let filter = try #require((linear.lastBody()["variables"] as? [String: Any])?["filter"] as? [String: Any])
        #expect((filter["team"] as? [String: Any])?["key"] as? [String: String] == ["eq": "ENG"])
        #expect(filter["assignee"] as? [String: [String: Bool]] == ["isMe": ["eq": true]])

        linear.on("/graphql", ["data": ["issues": ["nodes": []], "issue": ["identifier": "ENG-12", "title": "Slow search", "url": "u", "state": ["type": "completed"]]]])
        #expect(try await sync().closed == 0)
    }

    @Test func linearNeedsAKey() async throws {
        let database = try StudioDatabase()
        await #expect(throws: TaskSourceError("Add a Linear API key in Settings → Task Sources.")) {
            try await TaskSourceSync.run(TaskSourceConfig(kind: .linear(team: "ENG")), project: try project(database).id, tasks: database.tasks, vault: MemoryVault())
        }
    }

    @Test func jiraIssuesFollowTheirQuery() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let jira = FakeServer()
        jira.on("/rest/api/3/search/jql", ["issues": [["key": "OPS-4", "fields": [
            "summary": "Rotate keys",
            "description": ["type": "doc", "content": [
                ["type": "paragraph", "content": [["type": "text", "text": "Every 90 days."]]],
                ["type": "bulletList", "content": [["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "API"]]]]]]],
            ]],
            "status": ["statusCategory": ["key": "indeterminate"]],
        ]]]])
        let vault = MemoryVault()
        try vault.save("jira_token", as: TaskSourceSync.jiraTokenAccount(site: "https://acme.atlassian.net", email: "me@acme.com"))
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS ORDER BY created DESC"))
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, transport: jira.transport, atlassianMCP: nil)
        }
        let task = try #require(try await sync().created.first)
        #expect(task.title == "Rotate keys")
        #expect(task.details == "Every 90 days.\n\n- API\n\nJira issue OPS-4: https://acme.atlassian.net/browse/OPS-4")
        let request = try #require(jira.asked.withLock { $0.first })
        #expect(request.url?.query(percentEncoded: false)?.contains("jql=(project = OPS) AND statusCategory != Done ORDER BY created DESC") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("me@acme.com:jira_token".utf8).base64EncodedString())

        jira.on("/rest/api/3/search/jql", ["issues": []])
        jira.on("/rest/api/3/issue/OPS-4", ["key": "OPS-4", "fields": ["summary": "Rotate keys", "status": ["name": "Closed", "statusCategory": ["key": "done"]]]])
        // Jira's statuses set none of ours until the source is told to follow them.
        #expect(try await sync().closed == 0)
        TrackerSyncSettings(isOn: true, states: [.done: "Closed"]).save(for: source.id)
        defer { UserDefaults.standard.removeObject(forKey: "TrackerSync.\(source.id.uuidString)") }
        #expect(try await sync().closed == 1)
    }
}

/// GitHub's search and Actions as they are, on the public `GITHUB_LIVE_REPO`: the queries are accepted and
/// what comes back parses.
@Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_LIVE_REPO"] != nil), .timeLimit(.minutes(2)))
func liveGitHubPullRequestsAndCI() async throws {
    let environment = ProcessInfo.processInfo.environment
    let api = GitHubAPI(repository: environment["GITHUB_LIVE_REPO"]!, token: environment["GITHUB_LIVE_TOKEN"], transport: urlSessionTransport)
    for wait in TaskSourceConfig.PullRequestWait.allCases {
        let items = try await GitHubPullRequests(api: api, waitingFor: wait, labels: [], assignee: nil).open()
        print("\(wait): \(items.count) pull requests; first: \(items.first?.title ?? "—")")
        #expect(items.allSatisfy { $0.url.contains("/pull/") })
    }
    let failing = try await GitHubFailingCI(api: api, branch: "").open()
    print("failing workflows: \(failing.map(\.title))")
    #expect(failing.allSatisfy { $0.title.hasPrefix("CI failed: ") })
}
