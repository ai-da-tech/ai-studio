import Foundation
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

/// Answers by "METHOD /path" from a table, recording what was asked.
private final class Routes: Sendable {
    let requests = Mutex<[(call: String, body: Data)]>([])
    let answers: [String: Data]

    init(_ answers: [String: Any]) { self.answers = answers.mapValues { try! JSONSerialization.data(withJSONObject: $0) } }

    var transport: HTTPTransport {
        { request in
            let call = "\(request.httpMethod ?? "GET") \(request.url!.path(percentEncoded: true))"
            self.requests.withLock { $0.append((call, request.httpBody ?? Data())) }
            return (self.answers[call] ?? Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    var calls: [String] { requests.withLock { $0.map(\.call) } }
    func body(of call: String) -> [String: Any]? {
        requests.withLock { $0.last { $0.call == call }?.body }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

@Suite struct TrackerSyncTests {
    @Test(arguments: ["To Do", "Blocked", "In Progress", "missing", "local change"])
    func jiraChecksBothSidesBeforeMoving(_ scenario: String) async throws {
        let site = "https://acme.atlassian.net"
        let email = "me@acme.com"
        let source = TaskSourceConfig(kind: .jira(site: site, email: email, jql: ""))
        let vault = MemoryVault()
        try vault.save("t", as: TaskSourceSync.jiraTokenAccount(site: site, email: email))
        let path = "/rest/api/3/issue/OPS-1"
        let state = scenario == "local change" ? "To Do" : scenario
        let issue: [String: Any] = ["key": "OPS-1", "fields": ["summary": "Check", "status": ["name": state]]]
        let routes = Routes([
            "GET " + path + "/transitions": ["transitions": [["id": "11", "name": "In Progress"]]],
            "GET " + path: scenario == "missing" ? [:] : issue
        ])
        let settings = TrackerSyncSettings(isOn: true, states: [.running: "In Progress"])
        do {
            let moved = try await TaskSourceReport.push(.running, reference: "OPS-1", source: source,
                settings: settings, expectedState: "To Do", stillCurrent: { scenario != "local change" },
                vault: vault, transport: routes.transport)
            #expect(scenario != "Blocked" && scenario != "missing")
            #expect((moved != nil) == (scenario == "To Do"))
        } catch is TaskSourceError {
            #expect(scenario == "Blocked" || scenario == "missing")
        }
        #expect(routes.calls.contains("GET " + path))
        #expect(routes.calls.filter { $0.hasPrefix("POST ") } == (scenario == "To Do" ? ["POST " + path + "/transitions"] : []))
    }

    @Test func jiraDoesNotGuessAnAutomaticTransition() {
        let start = TrackerOutcome(id: "1", name: "Start → In Progress", isDone: false)
        let resume = TrackerOutcome(id: "2", name: "Resume → In Progress", isDone: false)
        let other = TrackerOutcome(id: "3", name: "Not Done", isDone: false)
        let finish = TrackerOutcome(id: "4", name: "Resolve", isDone: true)
        #expect(TaskSourceReport.jiraOutcome(for: .done, named: nil, among: [other, finish]) == finish)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: nil, among: [start]) == start)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: nil, among: [start, resume]) == nil)
        #expect(TaskSourceReport.jiraOutcome(for: .done, named: "Done", among: [other]) == nil)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: "in progress", among: [start]) == start)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: "In Progress", among: [start, resume]) == nil)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: "Resume", among: [start, resume]) == resume)
        #expect(TaskSourceReport.jiraOutcome(for: .running, named: "Start → In Progress", among: [start, resume]) == start)
    }

    @Test func aStatusPicksTheTrackersStateByItsName() {
        let jira = [
            TrackerOutcome(id: "11", name: "Start Progress → In Progress", isDone: false),
            TrackerOutcome(id: "21", name: "Send to Review → Code Review", isDone: false),
            TrackerOutcome(id: "31", name: "Done", isDone: true),
            TrackerOutcome(id: "41", name: "Back to To Do", isDone: false),
        ]
        #expect(TaskSourceReport.outcome(for: .running, among: jira)?.id == "11")
        #expect(TaskSourceReport.outcome(for: .review, among: jira)?.id == "21")
        #expect(TaskSourceReport.outcome(for: .done, among: jira)?.id == "31")
        #expect(TaskSourceReport.outcome(for: .queued, among: jira)?.id == "41")
        // The user's own name for it wins.
        #expect(TaskSourceReport.outcome(for: .review, among: jira, named: "done")?.id == "31")

        // GitHub: an open issue only closes; a closed one reopens for any status but done.
        let open = [TrackerOutcome(id: "close", name: "Close as completed", isDone: true)]
        let closed = [TrackerOutcome(id: "reopen", name: "Reopen", isDone: false)]
        #expect(TaskSourceReport.outcome(for: .running, among: open) == nil)
        #expect(TaskSourceReport.outcome(for: .done, among: open)?.id == "close")
        #expect(TaskSourceReport.outcome(for: .running, among: closed)?.id == "reopen")
        #expect(TaskSourceReport.outcome(for: .done, among: closed) == nil)
    }

    @Test func settingsAreKeptPerSource() throws {
        let defaults = try #require(UserDefaults(suiteName: "TrackerSyncTests-\(UUID().uuidString)"))
        let source = UUID()
        #expect(TrackerSyncSettings.load(for: source, from: defaults) == TrackerSyncSettings())
        let settings = TrackerSyncSettings(isOn: true, states: [.review: "QA"])
        settings.save(for: source, to: defaults)
        #expect(TrackerSyncSettings.load(for: source, from: defaults) == settings)
        #expect(TrackerSyncSettings.load(for: UUID(), from: defaults).isOn == false)
        // How long a status holds before it is sent is the source's own; 90 seconds where none was kept.
        #expect(TrackerSyncSettings.load(for: source, from: defaults).settle == 90)
        TrackerSyncSettings(isOn: true, settle: 30).save(for: source, to: defaults)
        #expect(TrackerSyncSettings.load(for: source, from: defaults).settle == 30)
        defaults.set(["on": true], forKey: "TrackerSync.\(source.uuidString)")
        #expect(TrackerSyncSettings.load(for: source, from: defaults).settle == TrackerSyncSettings.defaultSettle)
    }

    @Test func trackerCommentsComeIntoTheHistoryOnceAndOursStayOut() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-sync-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#3", title: "Crash", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let routes = Routes(["GET /repos/acme/app/issues/3/comments": [
            ["id": 100, "body": "Still crashes on 26.1", "user": ["login": "ann"], "created_at": "2026-12-01T09:30:00Z"],
            ["id": 101, "body": "Fixed the start-up order.\n\n— AI Studio", "user": ["login": "bot"]],
        ]])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: routes.transport)
        #expect(try await TaskSourceSync.syncComments(with: reader, source: source, project: project.id, tasks: database.tasks) == 1)
        #expect(try await TaskSourceSync.syncComments(with: reader, source: source, project: project.id, tasks: database.tasks) == 0)

        let task = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#3"])
        let comments = try database.tasks.entries(of: task.id).compactMap { entry -> String? in
            if case .trackerComment(let id, let author, let text) = entry.kind { "\(id) \(author): \(text)" } else { nil }
        }
        #expect(comments == ["100 ann: Still crashes on 26.1"])
        // Its time is the tracker's, not when it was read.
        let entry = try #require(try database.tasks.entries(of: task.id).first { if case .trackerComment = $0.kind { true } else { false } })
        #expect(entry.at == ISO8601DateFormatter().date(from: "2026-12-01T09:30:00Z"))
        // One read before its time was taken moves to it on the next sync.
        try database.tasks.retime(entry.id, at: .now)
        _ = try await TaskSourceSync.syncComments(with: reader, source: source, project: project.id, tasks: database.tasks)
        #expect(try database.tasks.entries(of: task.id).first { $0.id == entry.id }?.at == ISO8601DateFormatter().date(from: "2026-12-01T09:30:00Z"))
    }

    @Test func failedCommentReadDoesNotDiscardOtherNews() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/news-\(UUID())"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        let items = [3, 4].map { SourceItem(reference: "acme/app#\($0)", title: "Test", details: "", url: "", isOpen: true) }
        _ = try database.tasks.sync(items, from: source, in: project.id)
        let routes = Routes(["GET /repos/acme/app/issues/3/comments": [["id": 100, "body": "Hello", "user": ["login": "ann"]]]])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: { request in
            if request.url?.path.hasSuffix("/4/comments") == true { throw URLError(.timedOut) }
            return try await routes.transport(request)
        })
        let task = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#3"])
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks) == [task.id: 1])
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks).isEmpty)
    }

    @Test func jiraDownloadsOnlyMissingFilesAndReportsWriteFailure() async throws {
        let site = "https://acme.atlassian.net"
        let routes = Routes(["GET /rest/api/3/issue/OPS-1": ["fields": ["attachment": [
            ["filename": "old.txt", "content": site + "/old"],
            ["filename": "new.txt", "content": site + "/new"]
        ]]]])
        let reader = try JiraIssues(site: site, email: "me@example.com", token: "t", jql: "", transport: routes.transport)
        let database = try StudioDatabase()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try database.projects.addLocal(folder: folder)
        let source = TaskSourceConfig(kind: .jira(site: site, email: "me@example.com", jql: ""))
        _ = try database.tasks.sync([SourceItem(reference: "OPS-1", title: "Test", details: "", url: "", isOpen: true)], from: source, in: project.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "old.txt"))
        let listed = ["OPS-1": ["old.txt", "new.txt"]]
        let failure = await TaskSourceSync.syncAttachments(with: reader, source: source, project: project.id, tasks: database.tasks,
                                                           listed: listed, folder: { _ in folder })
        #expect(failure == nil)
        #expect(routes.calls == ["GET /rest/api/3/issue/OPS-1", "GET /new"])
        let blocked = await TaskSourceSync.syncAttachments(with: reader, source: source, project: project.id, tasks: database.tasks,
                                                           listed: listed, folder: { _ in folder.appending(path: "old.txt") })
        #expect(blocked?.contains("OPS-1") == true)
    }

    @Test func newCommentsSayWhichTasksGotThem() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-news-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#3", title: "Crash", details: "", url: "", isOpen: true),
                                     SourceItem(reference: "acme/app#4", title: "Quiet", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let routes = Routes([
            "GET /repos/acme/app/issues/3/comments": [
                ["id": 100, "body": "Still crashes", "user": ["login": "ann"]],
                ["id": 102, "body": "And on 26.2", "user": ["login": "bob"]],
            ],
            "GET /repos/acme/app/issues/4/comments": [],
        ])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: routes.transport)
        let crash = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#3"])
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks) == [crash.id: 2])
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks).isEmpty)
    }

    @Test func myOwnCommentsComeIntoTheHistoryButAreNoNews() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-mine-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#6", title: "Crash", details: "", url: "", isOpen: true),
                                     SourceItem(reference: "acme/app#7", title: "Mine only", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let routes = Routes([
            "GET /user": ["id": 7, "login": "me"],
            "GET /repos/acme/app/issues/6/comments": [
                ["id": 300, "body": "Looking at it", "user": ["login": "me", "id": 7]],
                ["id": 301, "body": "Still crashes", "user": ["login": "ann", "id": 8]],
            ],
            "GET /repos/acme/app/issues/7/comments": [["id": 302, "body": "A note to myself", "user": ["login": "me", "id": 7]]],
        ])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: routes.transport)
        let tasks = try database.tasks.tasks(from: source.id, in: project.id)
        let crash = try #require(tasks["acme/app#6"]), mine = try #require(tasks["acme/app#7"])
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks) == [crash.id: 1])
        let kept = try database.tasks.entries(of: mine.id).filter { if case .trackerComment = $0.kind { true } else { false } }
        #expect(kept.count == 1)
        // Who I am is asked once a sync.
        #expect(routes.calls.filter { $0 == "GET /user" }.count == 1)
    }

    @Test func jiraTellsMyCommentsByMyAccount() async throws {
        let routes = Routes([
            "GET /rest/api/3/myself": ["accountId": "me-1", "displayName": "Andrey"],
            "GET /rest/api/3/issue/SHN-1/comment": ["comments": [
                ["id": "1", "author": ["accountId": "me-1", "displayName": "Andrey"], "body": "Mine", "created": "2026-12-16T10:00:00.000+0300"],
                ["id": "2", "author": ["accountId": "ann-2", "displayName": "Andrey"], "body": "A namesake's", "created": "2026-12-16T10:01:00.000+0300"],
            ]],
        ])
        let reader = try JiraIssues(site: "https://acme.atlassian.net", email: "me@acme.dev", token: "t", jql: "", transport: routes.transport)
        let account = try #require(await reader.account())
        #expect(try await reader.comments(of: "SHN-1").map(account.wrote) == [true, false])
    }

    @Test func aCommentOnADoneTaskOnlyMarksIt() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-done-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#5", title: "Crash", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let opened = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#5"])
        try database.tasks.setStatus(.done, of: opened.id)
        let task = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#5"])
        #expect(task.status == .done)
        let routes = Routes(["GET /repos/acme/app/issues/5/comments": [
            ["id": 201, "body": "Still crashes on 26.2", "user": ["login": "bob"]],
        ]])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: routes.transport)
        // Read, and said to have come in (the Kanban marks it), but the task stays done.
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks) == [task.id: 1])
        #expect(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#5"]?.status == .done)
    }

    @Test func aDoneTaskGoesBackToTheQueueWhenItsItemIsGivenBackToMe() throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-mine-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.dev", jql: ""))
        func item(_ state: String, mine: Bool, open: Bool = true) -> SourceItem {
            var item = SourceItem(reference: "SHN-1", title: "Crash", details: "", url: "", isOpen: open, state: state)
            item.isMine = mine
            return item
        }
        func status() throws -> TaskStatus? { try database.tasks.tasks(from: source.id, in: project.id)["SHN-1"]?.status }
        _ = try database.tasks.sync([item("In Progress", mine: true)], from: source, in: project.id)
        let task = try #require(try database.tasks.tasks(from: source.id, in: project.id)["SHN-1"])
        try database.tasks.setStatus(.done, of: task.id)
        // Still mine and as it was: done here stays done.
        _ = try database.tasks.sync([item("In Progress", mine: true)], from: source, in: project.id)
        #expect(try status() == .done)
        // Moved on by someone else, given to them: someone else's item stays done here.
        _ = try database.tasks.sync([item("Testing", mine: false)], from: source, in: project.id)
        #expect(try status() == .done)
        // Given back to me: back in the queue.
        _ = try database.tasks.sync([item("Testing", mine: true)], from: source, in: project.id)
        #expect(try status() == .queued)
        // Done again; the item leaves my list for someone else's (read apart), then comes back to me.
        try database.tasks.setStatus(.done, of: task.id)
        try database.tasks.noteMine(false, of: task.id)
        _ = try database.tasks.sync([item("Testing", mine: true)], from: source, in: project.id)
        #expect(try status() == .queued)
        // Done again, then reopened in the tracker while mine: its status there decides.
        try database.tasks.setStatus(.done, of: task.id)
        _ = try database.tasks.sync([item("Reopened", mine: true)], from: source, in: project.id)
        #expect(try status() == .queued)
    }

    @Test func aDoneTaskOffTheKanbanIsntReadForComments() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-old-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#6", title: "Old", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let task = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#6"])
        try database.tasks.setStatus(.done, of: task.id)
        let routes = Routes(["GET /repos/acme/app/issues/6/comments": [["id": 300, "body": "Hm", "user": ["login": "ann"]]]])
        let reader = GitHubIssues(repository: "acme/app", token: "t", transport: routes.transport)
        let later = Date.now.addingTimeInterval(3 * 24 * 3600 + 60)
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks,
                                                     watchesDone: 3 * 24 * 3600, now: later).isEmpty)
        #expect(routes.calls.isEmpty)
        // Still on it: read.
        #expect(try await TaskSourceSync.newComments(with: reader, source: source, project: project.id, tasks: database.tasks,
                                                     watchesDone: 3 * 24 * 3600) == [task.id: 1])
    }

    @Test func jiraSaysWhichIssuesAreMine() async throws {
        let routes = Routes([
            "GET /rest/api/3/myself": ["accountId": "me-1", "displayName": "Me"],
            "GET /rest/api/3/search/jql": ["issues": [
                ["key": "SHN-1", "fields": ["summary": "Mine", "status": ["name": "In Progress"], "assignee": ["accountId": "me-1"]]],
                ["key": "SHN-2", "fields": ["summary": "Theirs", "status": ["name": "In Progress"], "assignee": ["accountId": "ann-2"]]],
                ["key": "SHN-3", "fields": ["summary": "Nobody's", "status": ["name": "To Do"], "assignee": NSNull()]],
            ]],
        ])
        let reader = try JiraIssues(site: "https://acme.atlassian.net", email: "me@acme.dev", token: "t", jql: "", transport: routes.transport)
        let items = try await reader.open()
        #expect(items.map(\.isMine) == [true, false, false])
        // Who I am is asked once.
        #expect(routes.calls.filter { $0 == "GET /rest/api/3/myself" }.count == 1)
    }

    @Test func onlyRootTasksHaveCardsAndSidebarSelection() {
        let goal = ProjectTask(projectID: UUID(), title: "Goal")
        let child = ProjectTask(projectID: goal.projectID, title: "Child", status: .running, parentID: goal.id)
        let nested = ProjectTask(projectID: goal.projectID, title: "Nested", status: .waiting, parentID: child.id)
        let tasks = [goal, child, nested]
        let rows = KanbanSettings.families([(goal.projectID, nested), (goal.projectID, child)]) { _, id in
            tasks.first { $0.id == id }
        }
        #expect(rows.map(\.task.id) == [goal.id])
        #expect(rows.first?.running == true)
        #expect(rows.first?.waiting == true)
        #expect(tasks.filter { KanbanSettings.isShown($0, keepsDoneDays: 0) }.map(\.id) == [goal.id])
        for task in tasks {
            let root = KanbanSettings.root(of: task) { id in tasks.first { $0.id == id } }
            #expect(root.id == goal.id)
        }
    }

    @Test func theKanbanKeepsDoneTasksForTheDaysChosen() {
        var task = ProjectTask(projectID: UUID(), title: "T", status: .done)
        task.updatedAt = .now.addingTimeInterval(-2 * 24 * 3600)
        #expect(KanbanSettings.isShown(task, keepsDoneDays: 0))
        #expect(KanbanSettings.isShown(task, keepsDoneDays: 3))
        #expect(!KanbanSettings.isShown(task, keepsDoneDays: 1))
        task.status = .review
        #expect(KanbanSettings.isShown(task, keepsDoneDays: 1))
    }

    @Test func readsTrackersTimes() throws {
        let utc = { (text: String) in ISO8601DateFormatter().date(from: text) }
        let jira = try #require(TrackerComment.date("2026-12-11T10:15:30.123+0300"))
        #expect(abs(jira.timeIntervalSince(utc("2026-12-11T07:15:30Z")!) - 0.123) < 0.001)
        #expect(TrackerComment.date("2026-12-11T07:15:30Z") == utc("2026-12-11T07:15:30Z"))
        #expect(TrackerComment.date("2026-12-11 10:15:30+03:00") == utc("2026-12-11T07:15:30Z"))
        #expect(TrackerComment.date(nil) == nil && TrackerComment.date("soon") == nil)
    }

    @Test func gitLabLeavesItsSystemNotesOut() async throws {
        let routes = Routes(["GET /api/v4/projects/group%2Fapp/issues/7/notes": [
            ["id": 1, "body": "changed the description", "system": true, "author": ["username": "ann"]],
            ["id": 2, "body": "Looks wrong on iPad", "system": false, "author": ["username": "ann"]],
        ]])
        let api = try GitLabAPI(server: "https://gitlab.com", project: "group/app", token: "t", transport: routes.transport)
        let comments = try await GitLabIssues(api: api, labels: [], assignee: nil).comments(of: "group/app#7")
        #expect(comments == [TrackerComment(id: "2", author: "ann", body: "Looks wrong on iPad")])
    }

    @Test func aStatusChangeMovesTheItem() async throws {
        let routes = Routes(["GET /repos/acme/app/issues/5": ["state": "open"]])
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        let off = try await TaskSourceReport.push(.done, reference: "acme/app#5", source: source, settings: TrackerSyncSettings(),
                                                  vault: MemoryVault(), transport: routes.transport, atlassianMCP: nil)
        #expect(off == nil && routes.calls.isEmpty)

        let moved = try await TaskSourceReport.push(.done, reference: "acme/app#5", source: source, settings: TrackerSyncSettings(isOn: true),
                                                    vault: MemoryVault(), transport: routes.transport, atlassianMCP: nil)
        #expect(moved?.outcome.id == "close")
        #expect(routes.calls == ["GET /repos/acme/app/issues/5", "PATCH /repos/acme/app/issues/5"])
    }

    @Test func aTaskOfOurOwnIsCreatedInTheTrackerUnderItsParentsIssue() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-create-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .githubIssues(repository: "acme/app"))
        _ = try database.tasks.sync([SourceItem(reference: "acme/app#3", title: "Crash", details: "", url: "", isOpen: true)], from: source, in: project.id)
        let parent = try #require(try database.tasks.tasks(from: source.id, in: project.id)["acme/app#3"])
        let child = try database.tasks.add(ProjectTask(projectID: project.id, title: "Fix start-up order", details: "Init the store first.", parentID: parent.id))

        let routes = Routes([
            "POST /repos/acme/app/issues": ["number": 9, "id": 9009],
            "GET /repos/acme/app/issues/9": ["number": 9, "title": "Fix start-up order", "state": "open", "html_url": "https://github.com/acme/app/issues/9"],
        ])
        let created = try await TaskSourceSync.create(child, in: source, tasks: database.tasks, vault: MemoryVault(), transport: routes.transport)
        #expect(created.source == .item(source: source.id, reference: "acme/app#9", url: "https://github.com/acme/app/issues/9"))
        #expect(routes.body(of: "POST /repos/acme/app/issues")?["title"] as? String == "Fix start-up order")
        #expect(routes.body(of: "POST /repos/acme/app/issues/3/sub_issues")?["sub_issue_id"] as? Int == 9009)
        #expect(try database.tasks.task(child.id)?.source == created.source)
    }

    @Test func aTaskOfOurOwnGoesToJiraInTheProjectTypeAndToThePersonChosen() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/jira-create-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS"))
        let task = try database.tasks.add(ProjectTask(projectID: project.id, title: "Checkout fails", details: "Steps"))
        let vault = MemoryVault()
        try vault.save("t", as: TaskSourceSync.jiraTokenAccount(site: "https://acme.atlassian.net", email: "me@acme.com"))
        let routes = Routes([
            "GET /rest/api/3/issue/createmeta/SHOP/issuetypes": ["issueTypes": [["id": "1", "name": "Task"], ["id": "2", "name": "Bug"]]],
            "POST /rest/api/3/issue": ["key": "SHOP-42"],
            "GET /rest/api/3/issue/SHOP-42": ["key": "SHOP-42", "fields": [
                "summary": "Checkout fails", "status": ["name": "To Do", "statusCategory": ["key": "new"]],
                "description": ["type": "doc", "content": [["type": "paragraph", "content": [["type": "text", "text": "Steps"]]]]],
            ]],
        ])
        let choices = CreateChoices(project: "SHOP", type: TrackerIssueType(id: "2", name: "Bug"), assignee: TrackerPerson(id: "a1", name: "Ann"))
        let created = try await TaskSourceSync.create(task, in: source, tasks: database.tasks, vault: vault, transport: routes.transport, choices: choices)
        let fields = try #require(routes.body(of: "POST /rest/api/3/issue")?["fields"] as? [String: Any])
        #expect((fields["project"] as? [String: Any])?["key"] as? String == "SHOP", "the project chosen, not the JQL's")
        #expect((fields["issuetype"] as? [String: Any])?["id"] as? String == "2")
        #expect((fields["assignee"] as? [String: Any])?["accountId"] as? String == "a1")
        #expect(created.source == .item(source: source.id, reference: "SHOP-42", url: "https://acme.atlassian.net/browse/SHOP-42"))
        #expect(created.details == "Steps\n\nJira issue SHOP-42: https://acme.atlassian.net/browse/SHOP-42")
        #expect(try database.tasks.entries(of: task.id).last?.kind == .createdInTracker(tracker: "Jira", reference: "SHOP-42", assignee: "Ann"))
        #expect(source.jiraProject == "OPS")
    }

    @Test func jiraFindsTheProjectInTheQuery() {
        #expect(JiraIssues.project(in: "project = OPS AND status != Done") == "OPS")
        #expect(JiraIssues.project(in: "Project in (\"web\", OPS)") == "WEB")
        #expect(JiraIssues.project(in: "assignee = currentUser()") == nil)
    }
}

@Test func picturesAreFoundByTheNamesJiraWritesThem() {
    let text = """
    Исправить кнопки

    [media: image-20261210-125712.png]

    см. !shot one.png|width=400! и снова [media: image-20261210-125712.png]
    """
    #expect(TrackerAttachment.shown(in: text) == ["image-20261210-125712.png", "shot one.png"])
    #expect(TrackerAttachment.shown(in: "Wow! Great! Done.").isEmpty)
}

/// A status the tracker's state already stands for moves nothing; another one does.
@Test func anItemAlreadyThereIsLeftBe() {
    #expect(TaskSourceReport.isAlready(.running, state: "В разработке"))
    #expect(TaskSourceReport.isAlready(.review, state: "Code Review"))
    #expect(!TaskSourceReport.isAlready(.review, state: "В разработке"))
    #expect(!TaskSourceReport.isAlready(.running, state: nil))
}
