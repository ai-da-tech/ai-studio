import Foundation
import Secrets
import Store

/// Keeps a project's tasks in step with one of its sources: its open items that match, and the items of
/// tasks it made earlier that left that list — closed, or no longer matching — read one by one.
public enum TaskSourceSync {
    /// The keychain account of the GitHub token.
    public static let gitHubTokenAccount = "github-token"

    public static func run(
        _ source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
        vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport
    ) async throws -> SourceSyncResult {
        switch source.kind {
        case .githubIssues(let repository):
            let token = (try? vault.read(gitHubTokenAccount)) ?? nil
            let github = GitHubIssues(repository: repository, token: token, transport: transport)
            var items = try await github.open(labels: source.labels, assignee: source.assignee)
            let listed = Set(items.map(\.reference))
            for (reference, task) in try tasks.tasks(from: source.id, in: project) where task.status != .done && !listed.contains(reference) {
                guard let number = reference.split(separator: "#").last.flatMap({ Int($0) }) else { continue }
                if let item = try await github.issue(number) {
                    // Still open but filtered out, as when its label was taken off: it stays as it is.
                    if !item.isOpen { items.append(item) }
                } else {
                    items.append(SourceItem(reference: reference, title: task.title, details: task.details, url: task.source.url?.absoluteString ?? "", isOpen: false))
                }
            }
            return try tasks.sync(items, from: source, in: project)
        }
    }
}
