import Foundation
import MCPKit
import Secrets
import Store

/// A Jira project an issue can be created in.
public struct TrackerProject: Sendable, Hashable, Identifiable {
    /// Its key, such as `SHOP`.
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A kind of issue a project takes: Task, Bug, Story.
public struct TrackerIssueType: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// What a new item is made with, where the tracker asks: Jira's project, issue type and assignee. Left empty, the
/// source's own project (its JQL's) and a Task, given to nobody.
public struct CreateChoices: Sendable, Hashable {
    public var project: String?
    public var type: TrackerIssueType?
    public var assignee: TrackerPerson?

    public init(project: String? = nil, type: TrackerIssueType? = nil, assignee: TrackerPerson? = nil) {
        self.project = project
        self.type = type
        self.assignee = assignee
    }
}

/// What a new Jira issue can be: the projects, their issue types and the people it can go to, through Jira's REST API
/// with the source's email and token — as creating goes, whether the source reads through atlassian-mcp or not.
public struct JiraChoices: Sendable {
    let site: URL
    let client: JSONClient

    public init(site: String, email: String, token: String, transport: @escaping HTTPTransport = urlSessionTransport) throws {
        self.site = try JiraIssues.siteURL(site)
        let credentials = Data("\(email):\(token)".utf8).base64EncodedString()
        client = JSONClient(base: self.site, headers: ["Authorization": "Basic \(credentials)"], transport: transport, name: "Jira") { status in
            status == 401 || status == 403 ? " Check the email and the Jira API token." : ""
        }
    }

    /// The choices of a Jira source, with its token — its own, or its Atlassian MCP server's, as it reads.
    public static func `for`(_ source: TaskSourceConfig, vault: any SecretVault = KeychainVault(),
                             transport: @escaping HTTPTransport = urlSessionTransport, mcpServers: [MCPServerConfig] = []) throws -> JiraChoices {
        guard case .jira(let site, let email, _) = source.kind else { throw TaskSourceError("Only a Jira source has these choices.") }
        let own = ((try? vault.read(TaskSourceSync.jiraTokenAccount(site: site, email: email))) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        guard let token = own ?? TaskSourceSync.mcpJiraToken(site: site, email: email, in: mcpServers, vault: vault) else {
            throw TaskSourceError("Add the Jira API token for \(email) in Edit Project.")
        }
        return try JiraChoices(site: site, email: email, token: token, transport: transport)
    }

    /// Projects the account can see, by part of a name or key; empty finds the first ones.
    public func projects(matching query: String) async throws -> [TrackerProject] {
        let found = try await client.get("rest/api/3/project/search", query: [
            URLQueryItem(name: "query", value: query.trimmingCharacters(in: .whitespaces)), URLQueryItem(name: "maxResults", value: "50"),
        ]) as? [String: Any]
        return (found?["values"] as? [[String: Any]] ?? []).compactMap { project in
            guard let key = project["key"] as? String, let name = project["name"] as? String else { return nil }
            return TrackerProject(id: key, name: name)
        }
    }

    /// The kinds of issue the project takes, sub-tasks left out (they need a parent).
    public func issueTypes(in project: String) async throws -> [TrackerIssueType] {
        let found = try await client.get("rest/api/3/issue/createmeta/\(project)/issuetypes") as? [String: Any]
        // Jira Cloud answers with "issueTypes"; some versions with "values".
        let types = found?["issueTypes"] as? [[String: Any]] ?? found?["values"] as? [[String: Any]] ?? []
        let plain = Self.plainType(in: types)?["id"] as? String
        // The type an issue gets when nobody picks one goes first.
        let ordered = types.filter { $0["id"] as? String == plain } + types.filter { $0["id"] as? String != plain }
        return ordered.compactMap { type in
            guard type["subtask"] as? Bool != true, let id = type["id"] as? String, let name = type["name"] as? String else { return nil }
            return TrackerIssueType(id: id, name: name)
        }
    }

    /// The project's plain issue type, for an issue nobody picked a type for: its Task (by the name Jira
    /// keeps untranslated too, as sites in other languages call it “Задача”), else the first type on the
    /// level of tasks — not an epic above it nor a sub-task below.
    static func plainType(in types: [[String: Any]]) -> [String: Any]? {
        let level = types.filter { $0["subtask"] as? Bool != true && ($0["hierarchyLevel"] as? Int ?? 0) == 0 }
        // A Russian site's own type may be “Задача” in both names, while Jira's Story is called “История”.
        let task = ["task", "задача"]
        return level.first { task.contains(($0["untranslatedName"] as? String ?? "").lowercased()) }
            ?? level.first { task.contains(($0["name"] as? String ?? "").lowercased()) }
            ?? level.first ?? types.first { $0["subtask"] as? Bool != true }
    }

    /// The people an issue in the project may be given to, by part of a name or email.
    public func assignees(in project: String, matching query: String) async throws -> [TrackerPerson] {
        let found = try await client.get("rest/api/3/user/assignable/search", query: [
            URLQueryItem(name: "project", value: project), URLQueryItem(name: "query", value: query.trimmingCharacters(in: .whitespaces)),
            URLQueryItem(name: "maxResults", value: "20"),
        ]) as? [[String: Any]] ?? []
        return found.compactMap { user in
            guard user["active"] as? Bool != false, let id = user["accountId"] as? String, let name = user["displayName"] as? String else { return nil }
            return TrackerPerson(id: id, name: name, email: user["emailAddress"] as? String)
        }
    }
}
