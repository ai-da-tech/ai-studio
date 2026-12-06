import Environments
import Observation
import SwiftUI

/// The project's repositories as the Git window shows them: branches, the operation waiting and its conflicts.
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
    /// True until the first log of a repository has been read.
    private(set) var loadingLog = false
    /// The Commit and Push windows, over the window that asked for them: the project page (the Changes panel) or
    /// the Git window.
    var showsCommit = false
    var showsPush = false
    var sheetPlace = SheetPlace.project

    enum SheetPlace { case project, gitWindow }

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
    }

    /// Commit, then Push once the Commit window has gone.
    func showCommit(in place: SheetPlace) {
        sheetPlace = place
        showsCommit = true
    }

    func showPush(in place: SheetPlace) {
        sheetPlace = place
        showsPush = true
    }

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
            changed()
        }
    }
}

/// The project the Git window shows: the one last open on the main window's page.
@MainActor
@Observable
final class GitWindowTarget {
    static let shared = GitWindowTarget()

    private(set) var git: ProjectGit?
    private(set) var project = ""
    /// Starts a task for the project's agents with a title and what it is about.
    private(set) var askAgents: (String, String) -> Void = { _, _ in }

    func show(_ git: ProjectGit, project: String, askAgents: @escaping (String, String) -> Void) {
        if self.git !== git { self.git = git }
        if self.project != project { self.project = project }
        self.askAgents = askAgents
    }
}
