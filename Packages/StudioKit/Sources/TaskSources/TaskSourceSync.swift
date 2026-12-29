import Foundation
import MCPKit
import Secrets
import Store

/// Keeps a project's tasks in step with one of its sources: its open items that match, and the items of
/// tasks it made earlier that left that list — closed, or no longer matching — read one by one.
public enum TaskSourceSync {
    public static func due(_ sources: [TaskSourceConfig], lastRead: [UUID: Date], now: Date, force: Bool) -> [TaskSourceConfig] {
        sources.filter { source in
            guard source.isEnabled else { return false }
            guard !force, let last = lastRead[source.id], last <= now else { return true }
            return now.timeIntervalSince(last) >= Double(source.refreshInterval) - 1
        }
    }

    /// Reading a tracker is tried this many times, a pause growing between, before its error shows: a network hiccup
    /// or a busy server passes (the user, 2026-12-14: "can't be read" came up now and then).
    static let readAttempts = 5

    public static func withRetries<T: Sendable>(isolation: isolated (any Actor)? = #isolation, _ read: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await read()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < readAttempts, !Task.isCancelled else { throw error }
                try await Task.sleep(for: .seconds(min(8, 1 << (attempt - 1))))
                attempt += 1
            }
        }
    }

    /// New items given to an agent in one sync at most; the rest wait in the queue.
    public static let handOffLimit = 5

    /// Keychain accounts of the trackers' credentials.
    public static let gitHubTokenAccount = "github-token"
    public static let linearKeyAccount = "linear-api-key"
    /// A YouTrack, OpenProject or Redmine server's token, one per server.
    public static func youTrackTokenAccount(server: String) -> String { "youtrack-token:" + host(of: server) }
    public static func openProjectKeyAccount(server: String) -> String { "openproject-key:" + host(of: server) }
    public static func redmineKeyAccount(server: String) -> String { "redmine-key:" + host(of: server) }
    /// The same account the merge request window keeps a server's token under.
    public static func gitLabTokenAccount(server: String) -> String {
        GitLabMergeRequestOpener.tokenAccount(host: URL(string: server.hasPrefix("http") ? server : "https://" + server)?.host() ?? server)
    }
    static func host(of server: String) -> String {
        (URL(string: server.hasPrefix("http") ? server : "https://" + server)?.host() ?? server).lowercased()
    }

    /// The token of a GitLab MCP server among `servers` that reaches `host` (gitlab.com when it names none),
    /// filled in from the keychain when the server keeps a reference.
    static func mcpGitLabToken(host: String, in servers: [MCPServerConfig], vault: any SecretVault) -> String? {
        for server in servers {
            guard case .stdio(_, _, let env) = server.transport, let token = env["GITLAB_TOKEN"] ?? env["GITLAB_PERSONAL_ACCESS_TOKEN"], !token.isEmpty else { continue }
            let serverHost = (env["GITLAB_HOST"] ?? env["GITLAB_API_URL"]).map { Self.host(of: $0) } ?? "gitlab.com"
            guard serverHost == host else { continue }
            guard let resolved = try? MCPSecrets.resolve(MCPServerConfig(name: server.name, transport: .stdio(command: "", args: [], env: ["GITLAB_TOKEN": token])), from: vault),
                  case .stdio(_, _, let filled) = resolved.transport, let value = filled["GITLAB_TOKEN"], !value.isEmpty else { continue }
            return value
        }
        return nil
    }

    /// The Jira token of an Atlassian MCP server among `servers` for this site and account.
    static func mcpJiraToken(site: String, email: String, in servers: [MCPServerConfig], vault: any SecretVault) -> String? {
        for server in servers {
            guard case .stdio(_, _, let env) = server.transport, let url = env["JIRA_URL"], let token = env["JIRA_API_TOKEN"], !token.isEmpty,
                  host(of: url) == host(of: site), env["JIRA_USERNAME"]?.caseInsensitiveCompare(email) == .orderedSame,
                  let resolved = try? MCPSecrets.resolve(MCPServerConfig(name: server.name, transport: .stdio(command: "", args: [], env: ["JIRA_API_TOKEN": token])), from: vault),
                  case .stdio(_, _, let filled) = resolved.transport, let value = filled["JIRA_API_TOKEN"], !value.isEmpty else { continue }
            return value
        }
        return nil
    }

    /// A Jira source for the project's Atlassian MCP server, for a project that has the server but no Jira
    /// source yet: the issues assigned to that account and not done.
    public static func suggestedJira(from servers: [MCPServerConfig], besides sources: [TaskSourceConfig]) -> TaskSourceConfig.Kind? {
        guard !sources.contains(where: { if case .jira = $0.kind { true } else { false } }) else { return nil }
        for server in servers {
            guard case .stdio(_, _, let env) = server.transport, let url = env["JIRA_URL"], !url.isEmpty,
                  let email = env["JIRA_USERNAME"], !email.isEmpty, env["JIRA_API_TOKEN"]?.isEmpty == false else { continue }
            return .jira(site: url, email: email, jql: "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC")
        }
        return nil
    }

    public static func jiraTokenAccount(site: String, email: String) -> String { "jira-token:\(email)@\(URL(string: site)?.host() ?? site)" }

    /// `mcpServers` are the project's: a GitLab source without a token of its own reads with the token of the
    /// project's GitLab MCP server on the same host.
    public static func run(
        _ source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
        vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
        atlassianMCP: URL? = AtlassianMCP.installed(), mcpServers: [MCPServerConfig] = [],
        restoreDismissed: Bool = false, attachmentsFolder: (@Sendable (UUID) -> URL)? = nil
    ) async throws -> SourceSyncResult {
        let reader = try reader(for: source, vault: vault, transport: transport, atlassianMCP: atlassianMCP, mcpServers: mcpServers)
        do {
            var result = try await sync(with: reader, source: source, project: project, tasks: tasks, restoreDismissed: restoreDismissed)
            // Comments are only read, so they come whether or not the task's status goes back to the tracker; one
            // the tracker won't give doesn't undo the items just synced, and the next sync tries again.
            result.commented = (try? await newComments(with: reader, source: source, project: project, tasks: tasks)) ?? [:]
            for id in result.restored { result.commented[id] = nil }
            result.comments = result.commented.values.reduce(0, +)
            if let attachmentsFolder {
                result.attachmentError = await syncAttachments(with: reader, source: source, project: project, tasks: tasks,
                                      listed: result.attachmentNames, folder: attachmentsFolder)
            }
            await reader.close()
            return result
        } catch {
            await reader.close()
            throw error
        }
    }

    /// `settings` are the source's own unless given; with them off the tracker changes no task's status.
    static func sync(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
                     restoreDismissed: Bool = false, settings: TrackerSyncSettings? = nil, watchesDone: TimeInterval = KanbanSettings.watchesDone(),
                     now: Date = .now) async throws -> SourceSyncResult {
        let settings = settings ?? TrackerSyncSettings.load(for: source.id)
        // A deletion made during the network request should survive this read.
        let restoring = restoreDismissed ? try tasks.dismissed(from: source.id) : []
        var items = try await reader.open()
        let listed = Set(items.map(\.reference))
        let known = try tasks.tasks(from: source.id, in: project)
        // A done task still on the Kanban whose item has left the list: its state as the tracker has it now, for its
        // card; and, where the user's item could be given to someone else, whose it is, so that given back it goes back
        // to the queue (only where the tracker says whose an item is).
        let watchesMine = (settings.isOn || !source.kind.isJira) && reader.knowsMine
        for (reference, task) in known where task.status == .done && !listed.contains(reference)
            && now.timeIntervalSince(task.updatedAt) < watchesDone {
            guard let item = try await reader.current(reference) else { continue }
            if let state = item.state { try tasks.noteTrackerState(state, of: task.id) }
            if watchesMine, task.trackerMine != false, let mine = item.isMine { try tasks.noteMine(mine, of: task.id) }
        }
        for (reference, task) in known where task.status != .done && !listed.contains(reference) {
            if let item = try await reader.current(reference) {
                // Still open but filtered out — moved on to testing, given to someone else, its label taken off: the
                // task stays, with the item's state and title as they are now (they stood as first read, 2026-12-15).
                items.append(item)
            } else {
                items.append(SourceItem(reference: reference, title: task.title, details: task.details, url: task.source.url?.absoluteString ?? "", isOpen: false))
            }
        }
        // Only a confirmed, explicitly mapped Jira state can finish a task.
        let followsStatus = settings.isOn || !source.kind.isJira
        var result = try tasks.sync(items, from: source, in: project, followsStatus: followsStatus,
                              jiraDoneState: settings.isOn ? settings.states[.done] : nil, restoring: restoring) {
            TaskSourceReport.status(of: $0, settings: settings)
        }
        for item in items where !item.attachmentNames.isEmpty { result.attachmentNames[item.reference] = item.attachmentNames }
        return result
    }

    /// `atlassianMCP` is the atlassian-mcp program Jira sources go through; nil for Jira's REST API.
    static func reader(for source: TaskSourceConfig, vault: any SecretVault, transport: @escaping HTTPTransport, atlassianMCP: URL? = nil,
                       mcpServers: [MCPServerConfig] = []) throws -> any ItemReader {
        func secret(_ account: String) -> String? { ((try? vault.read(account)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
        func gitLabToken(_ server: String) -> String? {
            secret(gitLabTokenAccount(server: server)) ?? mcpGitLabToken(host: host(of: server), in: mcpServers, vault: vault)
        }
        switch source.kind {
        case .githubIssues(let repository):
            return GitHubIssues(repository: repository, token: secret(gitHubTokenAccount), labels: source.labels, assignee: source.assignee, transport: transport)
        case .githubPullRequests(let repository, let wait):
            return GitHubPullRequests(api: GitHubAPI(repository: repository, token: secret(gitHubTokenAccount), transport: transport),
                                      waitingFor: wait, labels: source.labels, assignee: source.assignee)
        case .githubFailingCI(let repository, let branch):
            return GitHubFailingCI(api: GitHubAPI(repository: repository, token: secret(gitHubTokenAccount), transport: transport), branch: branch)
        case .linear(let team):
            guard let key = secret(linearKeyAccount) else { throw TaskSourceError("Add a Linear API key in Settings → Task Sources.") }
            return LinearIssues(team: team, labels: source.labels, assignee: source.assignee, apiKey: key, transport: transport)
        case .jira(let site, let email, let jql):
            guard let token = secret(jiraTokenAccount(site: site, email: email)) ?? mcpJiraToken(site: site, email: email, in: mcpServers, vault: vault) else {
                throw TaskSourceError("Add the Jira API token for \(email) in Edit Project.")
            }
            // Through atlassian-mcp where it is installed; Jira's REST API directly otherwise.
            if let executable = atlassianMCP {
                let url = try JiraIssues.siteURL(site)
                let connection = AtlassianMCP.connection(executable: executable, site: url, email: email, token: token)
                let direct = try JiraIssues(site: site, email: email, token: token, jql: jql, transport: transport)
                return JiraMCPIssues(site: url, jql: jql, call: { tool, arguments in
                    try await connection.connect(timeout: .seconds(30))
                    return try await connection.call(tool, arguments: arguments)
                }, files: { tool, arguments in
                    try await connection.connect(timeout: .seconds(30))
                    return try await connection.files(tool, arguments: arguments)
                }, originalComments: { reference in
                    try await direct.comments(of: reference)
                }, stop: { await connection.stop() })
            }
            return try JiraIssues(site: site, email: email, token: token, jql: jql, transport: transport)
        case .gitlabIssues(let server, let project):
            let api = try GitLabAPI(server: server, project: project, token: gitLabToken(server), transport: transport)
            return GitLabIssues(api: api, labels: source.labels, assignee: source.assignee)
        case .gitlabMergeRequests(let server, let project):
            let api = try GitLabAPI(server: server, project: project, token: gitLabToken(server), transport: transport)
            return GitLabMergeRequests(api: api, labels: source.labels, reviewer: source.assignee)
        case .githubProject(let owner, let number):
            guard let token = secret(gitHubTokenAccount) else { throw TaskSourceError("GitHub's project boards need a GitHub token with read:project: add it in Edit Project → Task Sources.") }
            return GitHubProjectItems(api: GitHubProjectAPI(owner: owner, number: number, token: token, transport: transport), labels: source.labels, assignee: source.assignee)
        case .youTrack(let server, let query):
            guard let token = secret(youTrackTokenAccount(server: server)) else { throw TaskSourceError("Add the YouTrack token for this server in Edit Project → Task Sources.") }
            return YouTrackIssues(api: try YouTrackAPI(server: server, token: token, transport: transport), query: query)
        case .openProject(let server, let project):
            guard let key = secret(openProjectKeyAccount(server: server)) else { throw TaskSourceError("Add the OpenProject API key for this server in Edit Project → Task Sources.") }
            return OpenProjectWorkPackages(api: try OpenProjectAPI(server: server, project: project, key: key, transport: transport), labels: source.labels, assignee: source.assignee)
        case .redmine(let server, let project):
            guard let key = secret(redmineKeyAccount(server: server)) else { throw TaskSourceError("Add the Redmine API key for this server in Edit Project → Task Sources.") }
            return RedmineIssues(api: try RedmineAPI(server: server, project: project, key: key, transport: transport), labels: source.labels, assignee: source.assignee)
        }
    }
}

extension TaskSourceConfig.Kind {
    var isJira: Bool {
        if case .jira = self { return true }
        return false
    }
}
