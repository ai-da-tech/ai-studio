import AgentKit
import Foundation
import MCPKit
import Secrets
import Store

/// A way to finish an item in its tracker: close a GitHub issue, a Linear state, a Jira transition.
public struct TrackerOutcome: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    /// Whether it finishes the item, as opposed to another step such as "In Review".
    public let isDone: Bool

    public init(id: String, name: String, isDone: Bool) {
        self.id = id
        self.name = name
        self.isDone = isDone
    }
}

/// Someone an item can be given to in its tracker.
public struct TrackerPerson: Sendable, Hashable, Identifiable {
    /// The tracker's own id, such as Jira's account id.
    public let id: String
    public let name: String
    public let email: String?

    public init(id: String, name: String, email: String? = nil) {
        self.id = id
        self.name = name
        self.email = email
    }
}

/// Reports back to the tracker an item came from: a comment, and the item moved on if asked.
public protocol ItemWriter: Sendable {
    /// "GitHub", "Linear", "Jira".
    var trackerName: String { get }
    var uploader: (any TrackerUploader)? { get }
    /// The ways the item can be moved on; empty when it can only be commented on.
    func outcomes(of reference: String) async throws -> [TrackerOutcome]
    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws
    /// Whether the item can be given to someone else here.
    var canAssign: Bool { get }
    /// The people the item may be given to, found by part of a name or email; empty finds the first ones.
    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson]
    /// Gives the item to a person, or to nobody.
    func assign(_ reference: String, to person: TrackerPerson?) async throws
    /// Whether the item's priority can be set here, and to which, by name.
    var hasPriorities: Bool { get }
    func priorities(of reference: String) async throws -> [String]
    func setPriority(_ reference: String, to name: String) async throws
    /// Ends what the writer started, such as an MCP server's program.
    func close() async
}

extension ItemWriter {
    public var uploader: (any TrackerUploader)? { self as? any TrackerUploader }
    public func close() async {}
    public var canAssign: Bool { false }
    public func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] { [] }
    public func assign(_ reference: String, to person: TrackerPerson?) async throws {
        throw TaskSourceError("\(trackerName) items can’t be reassigned from AI Studio.")
    }
    public var hasPriorities: Bool { false }
    public func priorities(of reference: String) async throws -> [String] { [] }
    public func setPriority(_ reference: String, to name: String) async throws {
        throw TaskSourceError("Priorities of \(trackerName) items aren’t set from AI Studio.")
    }
}

/// People found by part of a name or email among those a tracker listed whole; all of them for an empty query.
func people(_ all: [TrackerPerson], matching query: String) -> [TrackerPerson] {
    let text = query.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return all }
    return all.filter { JiraTeam.person(TeamMember(id: $0.id, name: $0.name, email: $0.email), matches: text) || $0.id.localizedCaseInsensitiveContains(text) }
}

extension GitHubAPI {
    /// Those an issue of the repository can be given to, by login.
    func assignees(matching query: String) async throws -> [TrackerPerson] {
        let found = try await client.get("repos/\(repository)/assignees", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        return people(found.compactMap { ($0["login"] as? String).map { TrackerPerson(id: $0, name: $0) } }, matching: query)
    }

    /// Gives the issue to one person, or to nobody.
    func assign(_ number: Int, to person: TrackerPerson?) async throws {
        _ = try await client.patch("repos/\(repository)/issues/\(number)", body: ["assignees": person.map { [$0.id] } ?? []])
    }
}

public enum TaskSourceReport {
    /// The writer for a source's items; nil for failing CI, which has nothing to answer. `mcpServers` are the
    /// project's: a Jira or GitLab source without a token of its own writes with its MCP server's, as it reads.
    /// Jira is written through its REST API unless `atlassianMCP` is given: atlassian-mcp posts a comment as plain
    /// text, where the REST API takes it as a document with its lists, marks and code.
    public static func writer(
        for source: TaskSourceConfig, vault: any SecretVault = KeychainVault(),
        transport: @escaping HTTPTransport = urlSessionTransport, atlassianMCP: URL? = nil,
        mcpServers: [MCPServerConfig] = []
    ) throws -> (any ItemWriter)? {
        func secret(_ account: String) -> String? { ((try? vault.read(account)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
        switch source.kind {
        case .githubIssues(let repository):
            return GitHubWriter(api: GitHubAPI(repository: repository, token: secret(TaskSourceSync.gitHubTokenAccount), transport: transport), closes: true)
        case .githubPullRequests(let repository, _):
            return GitHubWriter(api: GitHubAPI(repository: repository, token: secret(TaskSourceSync.gitHubTokenAccount), transport: transport), closes: false)
        case .githubFailingCI:
            return nil
        case .linear:
            guard let key = secret(TaskSourceSync.linearKeyAccount) else { throw TaskSourceError("Add a Linear API key in Settings → Task Sources.") }
            return LinearWriter(apiKey: key, transport: transport)
        case .jira(let site, let email, _):
            guard let token = secret(TaskSourceSync.jiraTokenAccount(site: site, email: email))
                    ?? TaskSourceSync.mcpJiraToken(site: site, email: email, in: mcpServers, vault: vault) else {
                throw TaskSourceError("Add the Jira API token for \(email) in Edit Project.")
            }
            let url = try JiraIssues.siteURL(site)
            if let executable = atlassianMCP {
                // Its write tools, which a task source's own server leaves off.
                let connection = AtlassianMCP.connection(executable: executable, site: url, email: email, token: token, readOnly: false)
                return JiraMCPWriter(call: { tool, arguments in
                    try await connection.connect(timeout: .seconds(30))
                    return try await connection.call(tool, arguments: arguments)
                }, stop: { await connection.stop() },
                   uploader: JiraRESTWriter(site: url, email: email, token: token, transport: transport))
            }
            return JiraRESTWriter(site: url, email: email, token: token, transport: transport)
        case .gitlabIssues(let server, let project), .gitlabMergeRequests(let server, let project):
            guard let token = secret(TaskSourceSync.gitLabTokenAccount(server: server))
                    ?? TaskSourceSync.mcpGitLabToken(host: TaskSourceSync.host(of: server), in: mcpServers, vault: vault) else {
                throw TaskSourceError("Add a GitLab token for this server in Edit Project → Task Sources.")
            }
            let api = try GitLabAPI(server: server, project: project, token: token, transport: transport)
            if case .gitlabIssues = source.kind { return GitLabWriter(api: api, isIssues: true) }
            return GitLabWriter(api: api, isIssues: false)
        case .githubProject(let owner, let number):
            let token = secret(TaskSourceSync.gitHubTokenAccount)
            return GitHubProjectWriter(api: GitHubProjectAPI(owner: owner, number: number, token: token, transport: transport), token: token, transport: transport)
        case .youTrack(let server, _):
            guard let token = secret(TaskSourceSync.youTrackTokenAccount(server: server)) else { throw TaskSourceError("Add the YouTrack token for this server in Edit Project → Task Sources.") }
            return YouTrackWriter(api: try YouTrackAPI(server: server, token: token, transport: transport))
        case .openProject(let server, let project):
            guard let key = secret(TaskSourceSync.openProjectKeyAccount(server: server)) else { throw TaskSourceError("Add the OpenProject API key for this server in Edit Project → Task Sources.") }
            return OpenProjectWriter(api: try OpenProjectAPI(server: server, project: project, key: key, transport: transport))
        case .redmine(let server, let project):
            guard let key = secret(TaskSourceSync.redmineKeyAccount(server: server)) else { throw TaskSourceError("Add the Redmine API key for this server in Edit Project → Task Sources.") }
            return RedmineWriter(api: try RedmineAPI(server: server, project: project, key: key, transport: transport))
        }
    }
}

// MARK: GitHub

/// A comment on the issue or pull request, and for an issue, closing it as completed.
struct GitHubWriter: ItemWriter {
    let api: GitHubAPI
    /// Issues close; pull requests are only commented on, their merge is the user's.
    let closes: Bool
    var trackerName: String { "GitHub" }
    var canAssign: Bool { true }

    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        try await api.assignees(matching: query)
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        guard let number = number(in: reference) else { throw TaskSourceError("“\(reference)” isn’t an issue of \(api.repository).") }
        try await api.assign(number, to: person)
    }

    /// Closing an open issue, or reopening a closed one.
    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        guard closes, let number = number(in: reference) else { return [] }
        let issue = try await api.find("issues/\(number)")
        if issue?["state"] as? String == "closed" {
            return [TrackerOutcome(id: "reopen", name: String(localized: "Reopen"), isDone: false)]
        }
        return [TrackerOutcome(id: "close", name: String(localized: "Close as completed"), isDone: true)]
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        guard let number = number(in: reference) else { throw TaskSourceError("“\(reference)” isn’t an issue of \(api.repository).") }
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await api.client.post("repos/\(api.repository)/issues/\(number)/comments", body: ["body": comment])
        }
        switch outcome?.id {
        case "close": _ = try await api.client.patch("repos/\(api.repository)/issues/\(number)", body: ["state": "closed", "state_reason": "completed"])
        case "reopen": _ = try await api.client.patch("repos/\(api.repository)/issues/\(number)", body: ["state": "open"])
        default: break
        }
    }
}

// MARK: Linear

/// A comment, and the issue moved to one of its team's finished states.
struct LinearWriter: ItemWriter {
    let client: JSONClient
    var trackerName: String { "Linear" }
    var canAssign: Bool { true }
    var hasPriorities: Bool { true }

    /// Linear's priorities, fixed: their numbers in its API.
    static let priorities: [(name: String, value: Int)] = [("Urgent", 1), ("High", 2), ("Medium", 3), ("Low", 4), ("No priority", 0)]

    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        let text = query.trimmingCharacters(in: .whitespaces)
        let filter: [String: Any] = text.isEmpty ? ["active": ["eq": true]]
            : ["active": ["eq": true], "or": [["name": ["containsIgnoreCase": text]], ["displayName": ["containsIgnoreCase": text]], ["email": ["containsIgnoreCase": text]]]]
        let data = try await self.query("query($filter: UserFilter) { users(filter: $filter, first: 50) { nodes { id name email } } }", ["filter": filter])
        let nodes = (data["users"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        return nodes.compactMap { user in
            (user["id"] as? String).map { TrackerPerson(id: $0, name: user["name"] as? String ?? $0, email: user["email"] as? String) }
        }
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        let id = try await issue(reference)["id"] as? String ?? reference
        _ = try await query("mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }",
                            ["id": id, "input": ["assigneeId": person.map { $0.id as Any } ?? NSNull()]])
    }

    func priorities(of reference: String) async throws -> [String] { Self.priorities.map(\.name) }

    func setPriority(_ reference: String, to name: String) async throws {
        guard let value = Self.priorities.first(where: { $0.name == name })?.value else { throw TaskSourceError("Linear has no priority \(name).") }
        let id = try await issue(reference)["id"] as? String ?? reference
        _ = try await query("mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }",
                            ["id": id, "input": ["priority": value]])
    }

    init(apiKey: String, transport: @escaping HTTPTransport, api: URL = URL(string: "https://api.linear.app/graphql")!) {
        client = JSONClient(base: api, headers: ["Authorization": apiKey], transport: transport, name: "Linear") { status in
            status == 400 || status == 401 ? " Check the Linear API key in Settings." : ""
        }
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        let issue = try await issue(reference)
        let states = (((issue["team"] as? [String: Any])?["states"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        // Finished ones first, completed before canceled; the others after them.
        let order = ["completed": 0, "canceled": 1, "started": 2, "unstarted": 3, "backlog": 4, "triage": 5]
        return states.sorted { order[$0["type"] as? String ?? "", default: 9] < order[$1["type"] as? String ?? "", default: 9] }
            .compactMap { state in
                guard let id = state["id"] as? String, let name = state["name"] as? String else { return nil }
                return TrackerOutcome(id: id, name: name, isDone: state["type"] as? String == "completed")
            }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        let id = try await issue(reference)["id"] as? String ?? reference
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await query("mutation($input: CommentCreateInput!) { commentCreate(input: $input) { success } }",
                                ["input": ["issueId": id, "body": comment]])
        }
        if let outcome {
            _ = try await query("mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success } }",
                                ["id": id, "input": ["stateId": outcome.id]])
        }
    }

    private func issue(_ reference: String) async throws -> [String: Any] {
        let data = try await query("query($id: String!) { issue(id: $id) { id team { states { nodes { id name type } } } } }", ["id": reference])
        guard let issue = data["issue"] as? [String: Any] else { throw TaskSourceError("Linear has no issue \(reference).") }
        return issue
    }

    private func query(_ text: String, _ variables: [String: Any]) async throws -> [String: Any] {
        let answer = try await client.post("", body: ["query": text, "variables": variables]) as? [String: Any] ?? [:]
        if let errors = answer["errors"] as? [[String: Any]], let first = errors.first {
            throw TaskSourceError("Linear: \(first["message"] as? String ?? "the request failed").")
        }
        return answer["data"] as? [String: Any] ?? [:]
    }
}

// MARK: Jira

/// Words of a finished status, to suggest that transition first.
private let doneWords = ["done", "closed", "resolved", "complete", "готово", "закрыт", "решен", "решён", "выполнен"]

private func isDoneName(_ name: String) -> Bool {
    let lower = name.lowercased()
    return doneWords.contains { lower.contains($0) }
}

/// Through atlassian-mcp's write tools: jira_get_transitions, jira_add_comment, jira_transition_issue,
/// jira_find_assignable_users and jira_assign_issue.
struct JiraMCPWriter: ItemWriter {
    // The connector has no upload tool. Use the same Jira account for explicit file transfers.
    let call: MCPToolCall
    var stop: @Sendable () async -> Void = {}
    var uploader: (any TrackerUploader)? = nil
    var trackerName: String { "Jira" }
    var canAssign: Bool { true }

    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        let result = try await call("jira_find_assignable_users", .object(["issue_key": .string(reference), "query": .string(query)]))
        try Self.check(result)
        let found = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any]
        return (found?["users"] as? [[String: Any]] ?? []).compactMap { user in
            guard let id = user["account_id"] as? String, let name = user["display_name"] as? String else { return nil }
            return TrackerPerson(id: id, name: name, email: user["email"] as? String)
        }
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        try Self.check(try await call("jira_assign_issue", .object(["issue_key": .string(reference), "account_id": .string(person?.id ?? "")])))
    }

    /// A failed call as an error; an atlassian-mcp too old for the tool says so.
    private static func check(_ result: ToolResult) throws {
        guard result.isError else { return }
        let unknown = result.content.localizedCaseInsensitiveContains("not found") || result.content.localizedCaseInsensitiveContains("unknown tool")
        throw TaskSourceError(unknown ? "This atlassian-mcp can’t reassign Jira issues; install a newer one." : "atlassian-mcp: " + result.content)
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        let result = try await call("jira_get_transitions", .object(["issue_key": .string(reference)]))
        guard !result.isError else { throw TaskSourceError("atlassian-mcp: " + result.content) }
        let transitions = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [[String: Any]] ?? []
        return transitions.compactMap { transition in
            let id = (transition["id"] as? String) ?? (transition["id"] as? Int).map(String.init)
            guard let id, let name = transition["name"] as? String else { return nil }
            let to = transition["to_status"] as? String
            return TrackerOutcome(id: id, name: to.map { $0 == name ? name : "\(name) → \($0)" } ?? name, isDone: isDoneName(to ?? name))
        }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: ToolResult
        if let outcome {
            var arguments: [String: JSONValue] = ["issue_key": .string(reference), "transition_id": .string(outcome.id)]
            if !text.isEmpty { arguments["comment"] = .string(text) }
            result = try await call("jira_transition_issue", .object(arguments))
        } else if !text.isEmpty {
            result = try await call("jira_add_comment", .object(["issue_key": .string(reference), "comment": .string(text)]))
        } else {
            return
        }
        if result.isError {
            // An older atlassian-mcp has no write tools.
            let unknown = result.content.localizedCaseInsensitiveContains("not found") || result.content.localizedCaseInsensitiveContains("unknown tool")
            throw TaskSourceError(unknown ? "This atlassian-mcp can’t write to Jira; install a newer one." : "atlassian-mcp: " + result.content)
        }
    }

    func close() async { await stop() }
}

/// Jira's REST API directly, where atlassian-mcp isn't installed.
struct JiraRESTWriter: ItemWriter {
    let client: JSONClient
    var trackerName: String { "Jira" }
    var canAssign: Bool { true }

    func assignees(of reference: String, matching query: String) async throws -> [TrackerPerson] {
        let found = try await client.get("rest/api/3/user/assignable/search", query: [
            URLQueryItem(name: "issueKey", value: reference), URLQueryItem(name: "query", value: query.trimmingCharacters(in: .whitespaces)),
            URLQueryItem(name: "maxResults", value: "20"),
        ]) as? [[String: Any]] ?? []
        return found.compactMap { user in
            guard user["active"] as? Bool != false, let id = user["accountId"] as? String, let name = user["displayName"] as? String else { return nil }
            return TrackerPerson(id: id, name: name, email: user["emailAddress"] as? String)
        }
    }

    func assign(_ reference: String, to person: TrackerPerson?) async throws {
        _ = try await client.put("rest/api/3/issue/\(reference)/assignee", body: ["accountId": person.map { $0.id as Any } ?? NSNull()])
    }

    init(site: URL, email: String, token: String, transport: @escaping HTTPTransport) {
        let credentials = Data("\(email):\(token)".utf8).base64EncodedString()
        client = JSONClient(base: site, headers: ["Authorization": "Basic \(credentials)"], transport: transport, name: "Jira") { status in
            status == 401 || status == 403 ? " Check the email and the Jira API token." : ""
        }
    }

    func outcomes(of reference: String) async throws -> [TrackerOutcome] {
        let found = try await client.get("rest/api/3/issue/\(reference)/transitions") as? [String: Any]
        return (found?["transitions"] as? [[String: Any]] ?? []).compactMap { transition in
            guard let id = transition["id"] as? String, let name = transition["name"] as? String else { return nil }
            let to = (transition["to"] as? [String: Any])
            let category = (to?["statusCategory"] as? [String: Any])?["key"] as? String
            let toName = to?["name"] as? String
            return TrackerOutcome(id: id, name: toName.map { $0 == name ? name : "\(name) → \($0)" } ?? name,
                                  isDone: category.map { $0 == "done" } ?? isDoneName(toName ?? name))
        }
    }

    func report(_ reference: String, comment: String, outcome: TrackerOutcome?) async throws {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            _ = try await client.post("rest/api/3/issue/\(reference)/comment", body: ["body": Self.document(text)])
        }
        if let outcome {
            _ = try await client.post("rest/api/3/issue/\(reference)/transitions", body: ["transition": ["id": outcome.id]])
        }
    }

    /// Markdown as an Atlassian document: headings, lists, code, quotes and marks as Jira shows them.
    static func document(_ text: String) -> [String: Any] { JiraMarkdown.document(text) }
}
