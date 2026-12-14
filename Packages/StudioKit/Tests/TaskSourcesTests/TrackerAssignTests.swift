import Foundation
import Store
import Synchronization
import Testing
@testable import TaskSources

/// Any tracker's API by method and path; keeps what was asked, with the bodies.
private final class FakeAPI: Sendable {
    let routes = Mutex<[String: Data]>([:])
    let asked = Mutex<[(String, String, Data)]>([])

    func on(_ route: String, _ json: Any) {
        routes.withLock { $0[route] = try! JSONSerialization.data(withJSONObject: json) }
    }

    var transport: HTTPTransport {
        { request in
            let url = request.url!
            let method = request.httpMethod ?? "GET"
            let body = request.httpBody ?? Data()
            self.asked.withLock { $0.append((method, url.path(), body)) }
            let found = self.routes.withLock { $0["\(method) \(url.path())"] }
            return (found ?? Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    var last: (String, String, [String: Any]) {
        let (method, path, body) = asked.withLock { $0.last! }
        return (method, path, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
    }
}

@Suite struct TrackerAssignTests {
    @Test func githubGivesTheIssueToOneLogin() async throws {
        let api = FakeAPI()
        api.on("GET /repos/acme/app/assignees", [["login": "ann"], ["login": "bob"]])
        let writer = GitHubWriter(api: GitHubAPI(repository: "acme/app", token: "t", transport: api.transport), closes: true)
        #expect(try await writer.assignees(of: "acme/app#3", matching: "an").map(\.id) == ["ann"])
        try await writer.assign("acme/app#3", to: TrackerPerson(id: "bob", name: "bob"))
        #expect(api.last.0 == "PATCH" && api.last.1 == "/repos/acme/app/issues/3" && api.last.2["assignees"] as? [String] == ["bob"])
        try await writer.assign("acme/app#3", to: nil)
        #expect((api.last.2["assignees"] as? [String])?.isEmpty == true)
    }

    @Test func redmineAssignsByUserIdAndSetsPriorityById() async throws {
        let api = FakeAPI()
        api.on("GET /projects/ops/memberships.json", ["memberships": [["user": ["id": 7, "name": "Анна Петрова"]], ["group": ["id": 9, "name": "Devs"]]]])
        api.on("GET /enumerations/issue_priorities.json", ["issue_priorities": [["id": 1, "name": "Low"], ["id": 2, "name": "High"]]])
        let writer = RedmineWriter(api: try RedmineAPI(server: "https://rm.acme.com", project: "ops", key: "k", transport: api.transport))
        #expect(try await writer.assignees(of: "ops#5", matching: "petrova").map(\.id) == ["7"])
        try await writer.assign("ops#5", to: TrackerPerson(id: "7", name: "Анна"))
        #expect(api.last.1 == "/issues/5.json" && (api.last.2["issue"] as? [String: Any])?["assigned_to_id"] as? String == "7")
        #expect(try await writer.priorities(of: "ops#5") == ["Low", "High"])
        try await writer.setPriority("ops#5", to: "High")
        #expect((api.last.2["issue"] as? [String: Any])?["priority_id"] as? Int == 2)
    }

    @Test func openProjectChangesLinksWithTheLockVersion() async throws {
        let api = FakeAPI()
        api.on("GET /api/v3/work_packages/12", ["lockVersion": 4])
        api.on("GET /api/v3/priorities", ["_embedded": ["elements": [["id": 8, "name": "Normal"], ["id": 9, "name": "High"]]]])
        let writer = OpenProjectWriter(api: try OpenProjectAPI(server: "https://op.acme.com", project: "demo", key: "k", transport: api.transport))
        try await writer.setPriority("demo#12", to: "High")
        #expect(api.last.0 == "PATCH" && api.last.2["lockVersion"] as? Int == 4)
        #expect(((api.last.2["_links"] as? [String: Any])?["priority"] as? [String: Any])?["href"] as? String == "/api/v3/priorities/9")
        try await writer.assign("demo#12", to: TrackerPerson(id: "3", name: "Ann"))
        #expect(((api.last.2["_links"] as? [String: Any])?["assignee"] as? [String: Any])?["href"] as? String == "/api/v3/users/3")
    }

    @Test func youTrackAssignsAndPrioritisesByCommand() async throws {
        let api = FakeAPI()
        let writer = YouTrackWriter(api: try YouTrackAPI(server: "https://acme.youtrack.cloud", token: "t", transport: api.transport))
        try await writer.assign("OPS-3", to: TrackerPerson(id: "ann", name: "Ann"))
        #expect(api.last.1 == "/api/commands" && api.last.2["query"] as? String == "Assignee ann")
        try await writer.assign("OPS-3", to: nil)
        #expect(api.last.2["query"] as? String == "Assignee Unassigned")
        try await writer.setPriority("OPS-3", to: "Show-stopper")
        #expect(api.last.2["query"] as? String == "Priority Show-stopper")
    }

    @Test func linearSetsItsPriorityNumber() async throws {
        let api = FakeAPI()
        api.on("POST /graphql", ["data": ["issue": ["id": "uuid-1"]]])
        let writer = LinearWriter(apiKey: "k", transport: api.transport)
        try await writer.setPriority("ENG-1", to: "High")
        #expect((api.last.2["variables"] as? [String: Any]).flatMap { ($0["input"] as? [String: Any])?["priority"] as? Int } == 2)
    }

    @Test func teamSignalsFromAnySource() {
        let issue = SourceTeam.issue(SourceItem(reference: "base/app#1", title: "A", details: "", url: "https://x", isOpen: true, phase: .inProgress,
                                                updated: Date(timeIntervalSince1970: 100), due: Date(timeIntervalSince1970: 50)))
        #expect(issue.phaseSince == Date(timeIntervalSince1970: 100) && issue.due == Date(timeIntervalSince1970: 50))
        let team = PeopleTeam(name: "Dev", stuckDays: 5)
        let signals = TeamBoard.signals(of: issue, in: team, now: Date(timeIntervalSince1970: 100 + 6 * 86_400))
        #expect(signals.stuckDays == 6 && signals.overdue)
    }
}
