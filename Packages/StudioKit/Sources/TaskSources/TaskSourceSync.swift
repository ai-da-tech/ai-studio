import Foundation
import MCPKit
import Secrets
import Store

/// Keeps a project's tasks in step with one of its sources: its open items that match, and the items of
/// tasks it made earlier that left that list — closed, or no longer matching — read one by one.
public enum TaskSourceSync {
    /// Keychain accounts of the trackers' credentials.
    public static let gitHubTokenAccount = "github-token"
    public static let linearKeyAccount = "linear-api-key"
    /// The same account the merge request window keeps a server's token under.
    public static func gitLabTokenAccount(server: String) -> String {
        GitLabMergeRequestOpener.tokenAccount(host: URL(string: server.hasPrefix("http") ? server : "https://" + server)?.host() ?? server)
    }
    public static func jiraTokenAccount(site: String, email: String) -> String { "jira-token:\(email)@\(URL(string: site)?.host() ?? site)" }

    public static func run(
        _ source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
        vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
        atlassianMCP: URL? = AtlassianMCP.installed()
    ) async throws -> SourceSyncResult {
        let reader = try reader(for: source, vault: vault, transport: transport, atlassianMCP: atlassianMCP)
        do {
            var result = try await sync(with: reader, source: source, project: project, tasks: tasks)
            if TrackerSyncSettings.load(for: source.id).isOn {
                result.comments = try await syncComments(with: reader, source: source, project: project, tasks: tasks)
            }
            await reader.close()
            return result
        } catch {
            await reader.close()
            throw error
        }
    }

    static func sync(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore) async throws -> SourceSyncResult {
        var items = try await reader.open()
        let listed = Set(items.map(\.reference))
        for (reference, task) in try tasks.tasks(from: source.id, in: project) where task.status != .done && !listed.contains(reference) {
            if let item = try await reader.current(reference) {
                // Still open but filtered out, as when its label was taken off: it stays as it is.
                if !item.isOpen { items.append(item) }
            } else {
                items.append(SourceItem(reference: reference, title: task.title, details: task.details, url: task.source.url?.absoluteString ?? "", isOpen: false))
            }
        }
        return try tasks.sync(items, from: source, in: project)
    }

    /// `atlassianMCP` is the atlassian-mcp program Jira sources go through; nil for Jira's REST API.
    static func reader(for source: TaskSourceConfig, vault: any SecretVault, transport: @escaping HTTPTransport, atlassianMCP: URL? = nil) throws -> any ItemReader {
        func secret(_ account: String) -> String? { ((try? vault.read(account)) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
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
            guard let token = secret(jiraTokenAccount(site: site, email: email)) else {
                throw TaskSourceError("Add the Jira API token for \(email) in Edit Project.")
            }
            // Through atlassian-mcp where it is installed; Jira's REST API directly otherwise.
            if let executable = atlassianMCP {
                let url = try JiraIssues.siteURL(site)
                let connection = AtlassianMCP.connection(executable: executable, site: url, email: email, token: token)
                return JiraMCPIssues(site: url, jql: jql, call: { tool, arguments in
                    try await connection.connect(timeout: .seconds(30))
                    return try await connection.call(tool, arguments: arguments)
                }, stop: { await connection.stop() })
            }
            return try JiraIssues(site: site, email: email, token: token, jql: jql, transport: transport)
        case .gitlabIssues(let server, let project):
            let api = try GitLabAPI(server: server, project: project, token: secret(gitLabTokenAccount(server: server)), transport: transport)
            return GitLabIssues(api: api, labels: source.labels, assignee: source.assignee)
        case .gitlabMergeRequests(let server, let project):
            let api = try GitLabAPI(server: server, project: project, token: secret(gitLabTokenAccount(server: server)), transport: transport)
            return GitLabMergeRequests(api: api, labels: source.labels, reviewer: source.assignee)
        }
    }
}
