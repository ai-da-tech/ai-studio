import Foundation
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

/// GitHub's issues API for one repository, in memory.
private final class FakeGitHub: Sendable {
    struct Issue {
        var title: String
        var body = ""
        var state = "open"
        var labels: [String] = ["ai"]
        var isPull = false
    }

    let issues = Mutex<[Int: Issue]>([:])
    let requests = Mutex<[URLRequest]>([])

    var transport: HTTPTransport {
        { request in
            self.requests.withLock { $0.append(request) }
            let url = try #require(request.url)
            let parts = url.path.split(separator: "/")
            func json(_ value: Any, _ status: Int = 200) -> (Data, HTTPURLResponse) {
                (try! JSONSerialization.data(withJSONObject: value), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            func object(_ number: Int, _ issue: Issue) -> [String: Any] {
                var object: [String: Any] = ["number": number, "title": issue.title, "body": issue.body, "state": issue.state,
                                             "html_url": "https://github.com/acme/app/issues/\(number)"]
                if issue.isPull { object["pull_request"] = ["url": "x"] }
                return object
            }
            if let last = parts.last, let number = Int(last) {
                guard let issue = self.issues.withLock({ $0[number] }) else { return json(["message": "Not Found"], 404) }
                return json(object(number, issue))
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let labels = query.first { $0.name == "labels" }?.value?.split(separator: ",").map(String.init) ?? []
            let open = self.issues.withLock { issues in
                issues.filter { $0.value.state == "open" && labels.allSatisfy($0.value.labels.contains) }.sorted { $0.key < $1.key }
            }
            return json(open.map { object($0.key, $0.value) })
        }
    }
}

@Suite struct TaskSourcesTests {
    @Test func issuesBecomeTasksAndFollowTheirIssues() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/sources-\(UUID().uuidString)"))
        let github = FakeGitHub()
        github.issues.withLock {
            $0[1] = .init(title: "Crash on start", body: "Steps: open it.")
            $0[2] = .init(title: "Dark mode")
            $0[3] = .init(title: "Not for agents", labels: ["design"])
            $0[4] = .init(title: "A pull request", isPull: true)
        }
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"), labels: ["ai"], handTo: "dev")
        let vault = MemoryVault()
        try vault.save("secret-token", as: TaskSourceSync.gitHubTokenAccount)
        func sync() async throws -> SourceSyncResult {
            try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, transport: github.transport)
        }

        let first = try await sync()
        #expect(first.created.map(\.title).sorted() == ["Crash on start", "Dark mode"])
        let crash = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#1"])
        #expect(crash.status == .queued && crash.assignee == nil)
        #expect(crash.details == "Steps: open it.\n\nGitHub issue: https://github.com/acme/app/issues/1")
        #expect(crash.source.label == "#1")
        #expect(crash.source.url?.absoluteString == "https://github.com/acme/app/issues/1")
        let request = try #require(github.requests.withLock { $0.first })
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token")
        #expect(request.url?.query?.contains("labels=ai") == true)

        // Nothing changed: nothing happens.
        #expect(try await sync() == SourceSyncResult())

        github.issues.withLock {
            $0[1]?.title = "Crash on start with no network"
            $0[2]?.state = "closed"
        }
        let second = try await sync()
        #expect(second.updated == 1 && second.closed == 0 && second.created.isEmpty)
        let tasks = try database.tasks.tasks(from: source.id, in: project.id)
        #expect(tasks["acme/app#1"]?.title == "Crash on start with no network")
        #expect(tasks["acme/app#2"]?.status == .queued)

        github.issues.withLock { $0[2]?.state = "open" }
        #expect(try await sync().reopened == 0)

        // Neither losing a label nor disappearing from GitHub completes local work.
        github.issues.withLock {
            $0[1]?.labels = []
            $0[2] = nil
        }
        let third = try await sync()
        #expect(third.closed == 0)
        let after = try database.tasks.tasks(from: source.id, in: project.id)
        #expect(after["acme/app#1"]?.status == .queued)
        #expect(after["acme/app#2"]?.status == .queued)
    }

    @Test func gitHubsRefusalsSayWhatToDo() async throws {
        let refusing: HTTPTransport = { request in
            (Data(#"{"message":"Not Found"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: TaskSourceError("404 from GitHub for acme/secret: Not Found A private repository needs a GitHub token in Settings.", status: 404)) {
            try await GitHubIssues(repository: "acme/secret", token: nil, transport: refusing).open(pages: 1)
        }
    }

    @Test func repositoriesOnGitHubAreRecognized() {
        #expect(TaskSourceConfig.gitHubRepository(from: "https://github.com/acme/app.git") == "acme/app")
        #expect(TaskSourceConfig.gitHubRepository(from: "git@github.com:acme/app.git") == "acme/app")
        #expect(TaskSourceConfig.gitHubRepository(from: "https://github.com/acme/app/") == "acme/app")
        #expect(TaskSourceConfig.gitHubRepository(from: "https://gitlab.com/acme/app") == nil)
        #expect(TaskSourceConfig(kind: .githubIssues(repository: "acme/app"), labels: ["ai", "bug"], assignee: "ann").title == "acme/app issues · ai, bug · @ann")
    }

    @Test func aProjectKeepsItsSources() throws {
        let database = try StudioDatabase()
        var project = try database.projects.addLocal(folder: URL(filePath: "/tmp/kept-\(UUID().uuidString)"))
        project.taskSources = [TaskSourceConfig(kind: .githubIssues(repository: "acme/app"), labels: ["ai"])]
        try database.projects.update(project)
        #expect(try database.projects.all().first { $0.id == project.id }?.taskSources == project.taskSources)
    }
}

/// The real API, when `GITHUB_LIVE_REPO` names a public repository with open issues (and `GITHUB_LIVE_LABEL`
/// optionally one of its labels): its open issues come without pull requests, and one reads back by number.
@Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_LIVE_REPO"] != nil), .timeLimit(.minutes(1)))
func liveGitHubIssues() async throws {
    let environment = ProcessInfo.processInfo.environment
    let github = GitHubIssues(repository: environment["GITHUB_LIVE_REPO"]!, token: environment["GITHUB_LIVE_TOKEN"], labels: environment["GITHUB_LIVE_LABEL"].map { [$0] } ?? [])
    let open = try await github.open(pages: 1)
    #expect(!open.isEmpty)
    #expect(open.allSatisfy { $0.isOpen && $0.url.contains("/issues/") })
    let first = try #require(open.first)
    let number = try #require(first.reference.split(separator: "#").last.flatMap { Int($0) })
    #expect(try await github.issue(number)?.title == first.title)
}

@Suite struct LinkedTaskTests {
    /// A task written here and sent to Jira becomes the issue's task: the next sync follows it like the source's own.
    @Test func aTaskSentToTheTrackerFollowsItsItem() throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/linked-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = SHOP"))
        let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "Checkout fails", details: "Steps"))
        let url = "https://acme.atlassian.net/browse/SHOP-42"
        try database.tasks.link(task.id, to: source.id, reference: "SHOP-42", url: url,
                                details: JiraIssues.details("Steps", key: "SHOP-42", url: url), tracker: "Jira", assignee: "Ann")
        #expect(try database.tasks.tasks(from: source.id, in: project.id)["SHOP-42"]?.id == task.id)
        let entries = try database.tasks.entries(of: task.id)
        #expect(entries.last?.kind == .createdInTracker(tracker: "Jira", reference: "SHOP-42", assignee: "Ann"))
        // Read back from Jira as it was sent: nothing to update.
        let item = SourceItem(reference: "SHOP-42", title: "Checkout fails", details: JiraIssues.details("Steps", key: "SHOP-42", url: url),
                              url: url, isOpen: true)
        let result = try database.tasks.sync([item], from: source, in: project.id)
        #expect(result.updated == 0 && result.created.isEmpty)
    }
}

@Test func sourceScheduleRespectsDisabledSourcesAndClockChanges() {
    let source = TaskSourceConfig(kind: .githubIssues(repository: "org/test"), refreshSeconds: 120)
    let off = TaskSourceConfig(kind: .linear(team: "dev"), isEnabled: false)
    let now = Date()
    func due(_ seconds: Double, force: Bool = false) -> [UUID] {
        TaskSourceSync.due([source, off], lastRead: [source.id: now.addingTimeInterval(-seconds)], now: now, force: force).map(\.id)
    }
    #expect(due(30).isEmpty)
    #expect(due(120) == [source.id])
    #expect(due(1, force: true) == [source.id])
    #expect(due(-100) == [source.id])
}
