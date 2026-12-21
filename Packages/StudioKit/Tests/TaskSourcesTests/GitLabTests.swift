import Foundation
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

/// GitLab's API by method and percent-encoded path; it keeps what was asked.
private final class FakeGitLab: Sendable {
    let routes = Mutex<[String: Data]>([:])
    let asked = Mutex<[(String, URL, Data)]>([])

    func on(_ route: String, _ json: Any) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        routes.withLock { $0[route] = data }
    }

    var transport: HTTPTransport {
        { request in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            self.asked.withLock { $0.append((method, url, request.httpBody ?? Data())) }
            #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "glpat")
            let found = self.routes.withLock { $0["\(method) \(url.path(percentEncoded: true))"] }
            return (found ?? Data(#"{"message":"404 Not Found"}"#.utf8), HTTPURLResponse(url: url, statusCode: found == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func query(_ index: Int) -> [String: String] {
        let url = asked.withLock { $0[index].1 }
        return Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
}

private func project(_ database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/gitlab-\(UUID().uuidString)"))
}

@Suite struct GitLabTests {
    let base = "/api/v4/projects/base%2Fshine"

    @Test func issuesBecomeTasksAndCloseWithThem() async throws {
        let gitlab = FakeGitLab()
        gitlab.on("GET \(base)/issues", [["iid": 12, "title": "Rotate keys", "description": "Every 90 days.", "state": "opened", "web_url": "https://gitlab.acme.com/base/shine/-/issues/12"]])
        let database = try StudioDatabase()
        let project = try project(database)
        let vault = MemoryVault()
        try vault.save("glpat", as: TaskSourceSync.gitLabTokenAccount(server: "https://gitlab.acme.com"))
        let source = TaskSourceConfig(kind: .gitlabIssues(server: "https://gitlab.acme.com", project: "base/shine"), labels: ["ai", "backend"], assignee: "none")
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, transport: gitlab.transport)
        }
        let task = try #require(try await sync().created.first)
        #expect(task.title == "Rotate keys")
        #expect(task.source.label == "#12")
        #expect(task.details == "Every 90 days.\n\nGitLab issue base/shine#12: https://gitlab.acme.com/base/shine/-/issues/12")
        #expect(gitlab.query(0) == ["state": "opened", "per_page": "100", "labels": "ai,backend", "assignee_id": "None"])

        gitlab.on("GET \(base)/issues", [Any]())
        gitlab.on("GET \(base)/issues/12", ["iid": 12, "title": "Rotate keys", "state": "closed", "web_url": "x"])
        #expect(try await sync().closed == 0)
    }

    @Test func mergeRequestsToReviewLeaveDraftsOut() async throws {
        let gitlab = FakeGitLab()
        gitlab.on("GET \(base)/merge_requests", [["iid": 7, "title": "Add CSI docs", "state": "opened", "source_branch": "feat/RD-414", "target_branch": "develop", "web_url": "https://gitlab.acme.com/base/shine/-/merge_requests/7"]])
        let api = try GitLabAPI(server: "gitlab.acme.com", project: "base/shine", token: "glpat", transport: gitlab.transport)
        let items = try await GitLabMergeRequests(api: api, labels: [], reviewer: "andrey").open()
        #expect(items.first?.reference == "base/shine!7")
        #expect(items.first?.title == "Review: Add CSI docs")
        #expect(items.first?.details.hasPrefix("Review the merge request base/shine!7 (feat/RD-414 → develop)") == true)
        #expect(gitlab.query(0)["wip"] == "no" && gitlab.query(0)["reviewer_username"] == "andrey")
        // Marked draft since: no longer one to review.
        gitlab.on("GET \(base)/merge_requests/7", ["iid": 7, "title": "Add CSI docs", "state": "opened", "draft": true, "web_url": "x"])
        #expect(try await GitLabMergeRequests(api: api, labels: [], reviewer: nil).current("base/shine!7")?.isOpen == false)
    }

    @Test func reportsWithANoteAndClosesTheIssue() async throws {
        let gitlab = FakeGitLab()
        gitlab.on("GET \(base)/issues/12", ["iid": 12, "state": "opened"])
        gitlab.on("POST \(base)/issues/12/notes", ["id": 1])
        gitlab.on("PUT \(base)/issues/12", ["iid": 12, "state": "closed"])
        let vault = MemoryVault()
        try vault.save("glpat", as: TaskSourceSync.gitLabTokenAccount(server: "https://gitlab.acme.com"))
        let source = TaskSourceConfig(kind: .gitlabIssues(server: "https://gitlab.acme.com", project: "base/shine"))
        let writer = try #require(try TaskSourceReport.writer(for: source, vault: vault, transport: gitlab.transport))
        #expect(writer.trackerName == "GitLab")
        let close = try #require(try await writer.outcomes(of: "base/shine#12").first)
        try await writer.report("base/shine#12", comment: "Fixed in !7.", outcome: close)
        let calls = gitlab.asked.withLock { $0.map { "\($0.0) \($0.1.path(percentEncoded: true))" } }
        #expect(calls == ["GET \(base)/issues/12", "GET \(base)/boards", "POST \(base)/issues/12/notes", "PUT \(base)/issues/12"])
        let last = gitlab.asked.withLock { $0.last!.2 }
        #expect((try JSONSerialization.jsonObject(with: last) as? [String: String]) == ["state_event": "close"])
    }

    @Test func boardColumnsAreStatesAndMovesSwapTheirLabels() async throws {
        let gitlab = FakeGitLab()
        gitlab.on("GET \(base)/boards", [["lists": [
            ["position": 1, "label": ["name": "Doing"]], ["position": 0, "label": ["name": "Ready"]], ["position": 2, "label": ["name": "Review"]],
        ]]])
        gitlab.on("GET \(base)/issues", [["iid": 3, "title": "Card", "state": "opened", "labels": ["backend", "Doing"], "web_url": "x",
                                          "assignee": ["username": "ann", "name": "Ann"]]])
        gitlab.on("GET \(base)/issues/3", ["iid": 3, "state": "opened", "labels": ["backend", "Doing"]])
        gitlab.on("PUT \(base)/issues/3", ["iid": 3])
        let api = try GitLabAPI(server: "gitlab.acme.com", project: "base/shine", token: "glpat", transport: gitlab.transport)
        let item = try #require(try await GitLabIssues(api: api, labels: [], assignee: nil).open().first)
        #expect(item.state == "Doing" && item.phase == .inProgress && item.assignee?.id == "ann")
        let writer = GitLabWriter(api: api, isIssues: true)
        let outcomes = try await writer.outcomes(of: "base/shine#3")
        #expect(outcomes.map(\.name) == ["Ready", "Review", "Close as completed"])
        try await writer.report("base/shine#3", comment: "", outcome: outcomes[1])
        let body = try JSONSerialization.jsonObject(with: gitlab.asked.withLock { $0.last!.2 }) as? [String: String]
        #expect(body == ["add_labels": "Review", "remove_labels": "Ready,Doing"])
    }
}
