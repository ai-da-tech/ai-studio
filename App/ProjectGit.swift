import Environments
import Observation
import SwiftUI

/// The project's repositories as the Git page shows them: branches, the operation waiting and its conflicts.
/// Everything runs through `GitRepository` on the project's host.
@MainActor
@Observable
final class ProjectGit {
    private(set) var roots: [String] = []
    var root: String? {
        didSet {
            guard oldValue != root else { return }
            log = []
            graph = []
            Task { await refresh() }
        }
    }
    private(set) var branches: [GitBranch] = []
    private(set) var defaultBranch: String?
    private(set) var state = GitState()
    /// The Log: commits newest first with their graph, for `logScope`.
    private(set) var log: [GitLogEntry] = []
    private(set) var graph: [GitGraphRow] = []
    var logScope = GitLogScope.all {
        didSet { if oldValue != logScope { Task { await refresh() } } }
    }
    private(set) var stashes: [GitStash] = []
    private(set) var tags: [String] = []
    /// Every repository's branch and ahead/behind, by root, for the lists of the project's repositories.
    private(set) var summaries: [String: GitSummary] = [:]
    /// True until the first log of a repository has been read.
    private(set) var loadingLog = false
    /// The Commit and Push windows, shown over the project page so the Changes panel and the Git page both open them.
    var showsCommit = false
    var showsPush = false

    /// The most commits the Log reads.
    static let logLimit = 5000
    /// What is running now, as a title; nil when idle.
    private(set) var busy: String?
    var error: String?
    /// Called after anything that changes the working copy, so the Changes panel reads it again.
    var changed: () -> Void = {}
    private var host: (any ProjectHost)?

    var repository: GitRepository? {
        guard let host, let root else { return nil }
        return GitRepository(root: root, host: host)
    }

    var removable: [GitBranch] { GitRepository.removable(branches, defaultBranch: defaultBranch) }

    func configure(host: any ProjectHost, roots: [String]) {
        self.host = host
        self.roots = roots
        if root == nil || !roots.contains(root ?? "") { root = roots.first } else { Task { await refresh() } }
        Task { await refreshSummaries() }
    }

    /// Reads every repository's summary at once.
    func refreshSummaries() async {
        guard let host else { return }
        let roots = roots
        let read = await withTaskGroup(of: (String, GitSummary?).self) { group in
            for root in roots {
                group.addTask { (root, try? await GitRepository(root: root, host: host).summary()) }
            }
            var read: [String: GitSummary] = [:]
            for await (root, summary) in group { if let summary { read[root] = summary } }
            return read
        }
        if read != summaries { summaries = read }
    }

    /// Commit, then Push once the Commit window has gone.
    func pushAfterCommit() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            showsPush = true
        }
    }

    func refresh() async {
        guard let repository else { return }
        do {
            async let branches = repository.branches()
            async let state = repository.state()
            if self.log.isEmpty { loadingLog = true }
            defer { loadingLog = false }
            async let log = repository.log(logScope, limit: Self.logLimit)
            async let stashes = repository.stashes()
            async let tags = repository.tags()
            self.branches = try await branches
            self.state = try await state
            self.stashes = (try? await stashes) ?? []
            self.tags = (try? await tags) ?? []
            let entries = try await log
            if entries != self.log {
                self.log = entries
                graph = GitGraphRow.layout(entries)
            }
            defaultBranch = try? await repository.defaultBranch()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Runs `action` on the repository, then reads everything again; a failure shows in the tab.
    func perform(_ title: String, _ action: @escaping @Sendable (GitRepository) async throws -> Void) {
        guard let repository, busy == nil else { return }
        busy = title
        error = nil
        Task {
            do { try await action(repository) } catch { self.error = error.localizedDescription }
            busy = nil
            await refresh()
            await refreshSummaries()
            changed()
        }
    }
}
