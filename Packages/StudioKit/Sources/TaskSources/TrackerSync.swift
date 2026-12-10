import AgentKit
import Foundation
import Secrets
import Store

/// A comment on a tracker's item.
public struct TrackerComment: Sendable, Equatable {
    public let id: String
    public let author: String
    public let body: String

    public init(id: String, author: String, body: String) {
        self.id = id
        self.author = author
        self.body = body
    }

    /// AI Studio's own reports end so; they aren't brought back as the tracker's comments.
    static let signature = "— AI Studio"
    var isOurs: Bool { body.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(Self.signature) }
}

/// Two-way sync of one source, off unless turned on: a task's status moves its item along in the tracker. The
/// item's comments come into the task's history either way, as they are only read. Kept per source in user defaults.
public struct TrackerSyncSettings: Equatable, Sendable {
    public var isOn: Bool
    /// The tracker's state or transition a status moves the item to, by name; empty picks one by its name.
    public var states: [TaskStatus: String]

    public init(isOn: Bool = false, states: [TaskStatus: String] = [:]) {
        self.isOn = isOn
        self.states = states
    }

    /// The statuses that move the item; waiting for the user stays in AI Studio.
    public static let statuses: [TaskStatus] = [.queued, .running, .review, .done]

    private static func key(_ source: UUID) -> String { "TrackerSync.\(source.uuidString)" }

    public static func load(for source: UUID, from defaults: UserDefaults = .standard) -> TrackerSyncSettings {
        guard let stored = defaults.dictionary(forKey: key(source)) else { return TrackerSyncSettings() }
        var states: [TaskStatus: String] = [:]
        for status in statuses { if let name = stored[status.rawValue] as? String, !name.isEmpty { states[status] = name } }
        return TrackerSyncSettings(isOn: stored["on"] as? Bool ?? false, states: states)
    }

    public func save(for source: UUID, to defaults: UserDefaults = .standard) {
        var stored: [String: Any] = ["on": isOn]
        for (status, name) in states { stored[status.rawValue] = name }
        defaults.set(stored, forKey: Self.key(source))
    }
}

extension TaskSourceReport {
    /// The status an open item's state in its tracker stands for: the one the source's settings name it for, else
    /// the one its name's words say, else its phase — to do is queued, in progress running. Nil leaves it be.
    public static func status(of item: SourceItem, settings: TrackerSyncSettings = TrackerSyncSettings()) -> TaskStatus? {
        guard item.isOpen else { return nil }
        if let name = item.state?.lowercased(), !name.isEmpty {
            if let named = settings.states.first(where: { $0.value.lowercased() == name })?.key { return named }
            for status in [TaskStatus.review, .running, .queued] where (stateWords[status] ?? []).contains(where: { name.contains($0) }) {
                return status
            }
        }
        switch item.phase {
        case .toDo?: return .queued
        case .inProgress?: return .running
        default: return nil
        }
    }

    /// Words a tracker's state for each status is usually named with, English and Russian.
    static let stateWords: [TaskStatus: [String]] = [
        .queued: ["to do", "todo", "open", "backlog", "reopen", "к выполнению", "открыт", "бэклог"],
        .running: ["in progress", "progress", "doing", "started", "in work", "в работе", "в разработке", "разработк", "выполняется"],
        .review: ["review", "ревью", "провер", "testing", "qa", "тест"],
    ]

    /// The outcome a status moves the item to: the one named in the settings, else the first whose name fits the
    /// status — done picks a finishing one — or nil when none does.
    public static func outcome(for status: TaskStatus, among outcomes: [TrackerOutcome], named: String? = nil) -> TrackerOutcome? {
        if let named, !named.isEmpty {
            return outcomes.first { $0.name.caseInsensitiveCompare(named) == .orderedSame || $0.name.localizedCaseInsensitiveContains(named) }
        }
        if status == .done { return outcomes.first(where: \.isDone) }
        // GitHub and GitLab: back from done is a reopen, whatever status it goes to.
        if let reopen = outcomes.first(where: { $0.id == "reopen" }) { return reopen }
        let words = stateWords[status] ?? []
        return outcomes.first { outcome in !outcome.isDone && words.contains { outcome.name.lowercased().contains($0) } }
    }

    /// Moves the item along for the task's new status; returns the outcome taken, nil when none fits.
    public static func push(_ status: TaskStatus, reference: String, source: TaskSourceConfig, settings: TrackerSyncSettings,
                            vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
                            atlassianMCP: URL? = AtlassianMCP.installed(), mcpServers: [MCPServerConfig] = []) async throws -> (tracker: String, outcome: TrackerOutcome)? {
        guard settings.isOn, TrackerSyncSettings.statuses.contains(status),
              let writer = try writer(for: source, vault: vault, transport: transport, atlassianMCP: atlassianMCP, mcpServers: mcpServers) else { return nil }
        do {
            let outcomes = try await writer.outcomes(of: reference)
            guard let outcome = outcome(for: status, among: outcomes, named: settings.states[status]) else {
                await writer.close()
                return nil
            }
            try await writer.report(reference, comment: "", outcome: outcome)
            await writer.close()
            return (writer.trackerName, outcome)
        } catch {
            await writer.close()
            throw error
        }
    }
}

extension TaskSourceSync {
    /// Brings new comments of the source's open items into their tasks' histories, each once; AI Studio's own
    /// reports are left out.
    static func syncComments(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore) async throws -> Int {
        var added = 0
        for (reference, task) in try tasks.tasks(from: source.id, in: project) where task.status != .done {
            let known = Set(try tasks.entries(of: task.id).compactMap { entry -> String? in
                if case .trackerComment(let id, _, _) = entry.kind { id } else { nil }
            })
            for comment in try await reader.comments(of: reference) where !known.contains(comment.id) && !comment.isOurs {
                try tasks.append(TaskEntry(taskID: task.id, kind: .trackerComment(id: comment.id, author: comment.author, text: comment.body)))
                added += 1
            }
        }
        return added
    }
}

// MARK: Each tracker's comments

extension GitHubIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        try await api.comments(of: reference)
    }
}

extension GitHubPullRequests {
    func comments(of reference: String) async throws -> [TrackerComment] {
        try await api.comments(of: reference)
    }
}

extension GitHubAPI {
    /// An issue's or pull request's conversation comments.
    func comments(of reference: String) async throws -> [TrackerComment] {
        guard let number = number(in: reference) else { return [] }
        let list = try await get("repos/\(repository)/issues/\(number)/comments", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        return list.compactMap { comment in
            guard let id = comment["id"] as? Int, let body = comment["body"] as? String else { return nil }
            return TrackerComment(id: String(id), author: (comment["user"] as? [String: Any])?["login"] as? String ?? "", body: body)
        }
    }
}

extension GitLabIssues {
    func comments(of reference: String) async throws -> [TrackerComment] { try await api.notes(of: reference, kind: "issues") }
}

extension GitLabMergeRequests {
    func comments(of reference: String) async throws -> [TrackerComment] { try await api.notes(of: reference, kind: "merge_requests") }
}

extension GitLabAPI {
    /// People's notes, oldest first; GitLab's own system notes ("changed the description") left out.
    func notes(of reference: String, kind: String) async throws -> [TrackerComment] {
        guard let iid = Self.iid(in: reference) else { return [] }
        let list = try await client.get(path("\(kind)/\(iid)/notes"), query: [URLQueryItem(name: "sort", value: "asc"), URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        return list.compactMap { note in
            guard note["system"] as? Bool != true, let id = note["id"] as? Int, let body = note["body"] as? String else { return nil }
            return TrackerComment(id: String(id), author: (note["author"] as? [String: Any])?["username"] as? String ?? "", body: body)
        }
    }
}

extension LinearIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        let data = try await query("query($id: String!) { issue(id: $id) { comments(first: 100) { nodes { id body user { name } } } } }", ["id": reference])
        let nodes = (((data["issue"] as? [String: Any])?["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        return nodes.compactMap { node in
            guard let id = node["id"] as? String, let body = node["body"] as? String else { return nil }
            return TrackerComment(id: id, author: (node["user"] as? [String: Any])?["name"] as? String ?? "", body: body)
        }
    }
}

extension JiraIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        let found = try await client.get("rest/api/3/issue/\(reference)/comment", query: [URLQueryItem(name: "maxResults", value: "100")]) as? [String: Any]
        return (found?["comments"] as? [[String: Any]] ?? []).compactMap { comment in
            guard let id = comment["id"] as? String else { return nil }
            let author = (comment["author"] as? [String: Any])?["displayName"] as? String ?? ""
            return TrackerComment(id: id, author: author, body: Self.plainText(comment["body"]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

extension JiraMCPIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        let result = try await call("jira_get_issue", .object([
            "issue_key": .string(reference), "fields": .string("comment"), "comment_limit": .number(100),
        ]))
        guard !result.isError else { throw TaskSourceError("atlassian-mcp: " + result.content) }
        let issue = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any]
        return (issue?["comments"] as? [[String: Any]] ?? []).compactMap { comment in
            guard let id = comment["id"] as? String, !id.isEmpty else { return nil }
            let author = (comment["author"] as? [String: Any])?["display_name"] as? String ?? ""
            return TrackerComment(id: id, author: author, body: (comment["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

// MARK: Creating items

/// A reader whose tracker can take a new item: GitHub and GitLab issues, Linear, Jira.
protocol ItemCreator: ItemReader {
    /// Creates the item, under `parent`'s item where the tracker has sub-items; returns its reference.
    func create(title: String, details: String, parent: String?) async throws -> String
}

extension TaskSourceConfig {
    /// Where its items live, for a menu: `owner/repo`, a Linear team, a Jira site.
    public var place: String {
        switch kind {
        case .githubIssues(let repository): "GitHub · \(repository)"
        case .githubPullRequests(let repository, _), .githubFailingCI(let repository, _): "GitHub · \(repository)"
        case .linear(let team): "Linear · \(team)"
        case .jira(let site, _, let jql): "Jira · " + (JiraIssues.project(in: jql) ?? URL(string: site)?.host() ?? site)
        case .gitlabIssues(_, let project), .gitlabMergeRequests(_, let project): "GitLab · \(project)"
        }
    }

    /// Whether AI Studio can create the source's items: issues, not pull requests, merge requests or CI runs.
    public var createsItems: Bool {
        switch kind {
        case .githubIssues, .gitlabIssues, .linear, .jira: true
        case .githubPullRequests, .githubFailingCI, .gitlabMergeRequests: false
        }
    }
}

extension TaskSourceSync {
    /// Creates an item for a task of AI Studio's own in the source's tracker — under its parent's item, where the
    /// parent has one there — and ties the task to it, so it syncs from then on.
    @discardableResult
    public static func create(
        _ task: ProjectTask, in source: TaskSourceConfig, tasks: TaskStore,
        vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
        mcpServers: [MCPServerConfig] = []
    ) async throws -> ProjectTask {
        // Jira's through its REST API: atlassian-mcp has no tool that creates issues.
        let reader = try reader(for: source, vault: vault, transport: transport, atlassianMCP: nil, mcpServers: mcpServers)
        guard let creator = reader as? any ItemCreator else {
            throw TaskSourceError("This source can’t create items; pick a source of issues.")
        }
        var parent: String?
        if let parentID = task.parentID, let parentTask = try tasks.task(parentID),
           case .item(let parentSource, let reference, _) = parentTask.source, parentSource == source.id {
            parent = reference
        }
        let reference = try await creator.create(title: task.title, details: task.details, parent: parent)
        let item = try await creator.current(reference)
        var task = task
        task.source = .item(source: source.id, reference: reference, url: item?.url ?? "")
        try tasks.update(task)
        return task
    }
}

extension GitHubIssues: ItemCreator {
    func create(title: String, details: String, parent: String?) async throws -> String {
        let issue = try await api.client.post("repos/\(api.repository)/issues", body: ["title": title, "body": details]) as? [String: Any]
        guard let created = issue?["number"] as? Int, let id = issue?["id"] as? Int else {
            throw TaskSourceError("GitHub didn’t say which issue it created.")
        }
        // Sub-issues take the new issue's id, not its number.
        if let parent, let parentNumber = number(in: parent) {
            _ = try await api.client.post("repos/\(api.repository)/issues/\(parentNumber)/sub_issues", body: ["sub_issue_id": id])
        }
        return "\(api.repository)#\(created)"
    }
}

extension GitLabIssues: ItemCreator {
    /// GitLab's issues have no sub-issues over this API; a child says whose part it is.
    func create(title: String, details: String, parent: String?) async throws -> String {
        var description = details
        if let parent, let iid = GitLabAPI.iid(in: parent) { description += (description.isEmpty ? "" : "\n\n") + "Part of #\(iid)" }
        let issue = try await api.client.post(api.path("issues"), body: ["title": title, "description": description]) as? [String: Any]
        guard let iid = issue?["iid"] as? Int else { throw TaskSourceError("GitLab didn’t say which issue it created.") }
        return "\(api.project)#\(iid)"
    }
}

extension LinearIssues: ItemCreator {
    func create(title: String, details: String, parent: String?) async throws -> String {
        let teams = try await query("query($key: String!) { teams(filter: { key: { eq: $key } }) { nodes { id } } }", ["key": team])
        guard let teamID = ((teams["teams"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["id"] as? String else {
            throw TaskSourceError("Linear has no team “\(team)”.")
        }
        var input: [String: Any] = ["teamId": teamID, "title": title, "description": details]
        if let parent {
            let found = try await query("query($id: String!) { issue(id: $id) { id } }", ["id": parent])
            if let id = (found["issue"] as? [String: Any])?["id"] as? String { input["parentId"] = id }
        }
        let created = try await query("mutation($input: IssueCreateInput!) { issueCreate(input: $input) { issue { identifier } } }", ["input": input])
        guard let identifier = ((created["issueCreate"] as? [String: Any])?["issue"] as? [String: Any])?["identifier"] as? String else {
            throw TaskSourceError("Linear didn’t say which issue it created.")
        }
        return identifier
    }
}

extension JiraIssues: ItemCreator {
    /// In the project the source's JQL names, else the parent's; a child is a sub-task of its parent.
    func create(title: String, details: String, parent: String?) async throws -> String {
        guard let project = Self.project(in: jql) ?? parent.flatMap({ $0.split(separator: "-").first.map(String.init) }) else {
            throw TaskSourceError("Name the Jira project in the source’s JQL, as “project = KEY”, to create issues there.")
        }
        let types = try await client.get("rest/api/3/issue/createmeta/\(project)/issuetypes") as? [String: Any]
        let list = (types?["issueTypes"] as? [[String: Any]]) ?? (types?["values"] as? [[String: Any]]) ?? []
        let type: [String: Any]? = parent != nil
            ? list.first { $0["subtask"] as? Bool == true }
            : list.first { $0["name"] as? String == "Task" } ?? list.first { $0["subtask"] as? Bool != true }
        var fields: [String: Any] = [
            "project": ["key": project], "summary": title,
            "issuetype": (type?["id"] as? String).map { ["id": $0] } ?? ["name": "Task"],
        ]
        if !details.isEmpty { fields["description"] = JiraRESTWriter.document(details) }
        if let parent, type != nil { fields["parent"] = ["key": parent] }
        let created = try await client.post("rest/api/3/issue", body: ["fields": fields]) as? [String: Any]
        guard let key = created?["key"] as? String else { throw TaskSourceError("Jira didn’t say which issue it created.") }
        return key
    }

    /// The project key in `project = KEY`, `project = "KEY"` or `project in (KEY, …)`.
    static func project(in jql: String) -> String? {
        let pattern = /(?i)project\s*(?:=|in\s*\()\s*"?([A-Za-z][A-Za-z0-9_]*)/
        return (try? pattern.firstMatch(in: jql)).map { String($0.output.1).uppercased() }
    }
}
