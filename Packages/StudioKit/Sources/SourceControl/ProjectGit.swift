import Foundation
import Environments
import Observation

/// The project's repositories as the Git page shows them: branches, the operation waiting and its conflicts.
/// Everything runs through `GitRepository` on the project's host.
@MainActor
@Observable
public final class ProjectGit {
    private let selectionKey: String?
    public private(set) var followsFiles: Bool

    public init(projectID: UUID? = nil) {
        let key = projectID.map { "git.selectedRepository." + $0.uuidString }
        selectionKey = key
        followsFiles = key.flatMap { UserDefaults.standard.string(forKey: $0) } == nil
    }

    public func selectRepository(_ path: String) {
        guard roots.contains(path) else { return }
        followsFiles = false
        if let selectionKey { UserDefaults.standard.set(path, forKey: selectionKey) }
        root = path
    }

    public func resumeFollowingFiles() {
        followsFiles = true
        if let selectionKey { UserDefaults.standard.removeObject(forKey: selectionKey) }
    }

    public func followFile(_ path: String) {
        guard followsFiles, let match = roots.filter({ path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") })
            .max(by: { $0.count < $1.count }), match != root else { return }
        root = match
    }

    public private(set) var roots: [String] = []
    public var root: String? {
        didSet {
            guard oldValue != root else { return }
            log = []
            graph = []
            // Nor are its branches, state, stashes and tags: the conflicts and the branch of the last repository were
            // shown over this one until its read ended (@architect, 2026-12-15).
            branches = []
            state = GitState()
            stashes = []
            tags = []
            defaultBranch = nil
            // A history filter belongs to its repository. Returning to it never checks out a branch.
            if let oldValue, roots.contains(oldValue) { historyScopes[oldValue] = logScope }
            changingRoot = true
            logScope = root.flatMap { historyScopes[$0] } ?? .all
            showsStashes = false
            changingRoot = false
            error = nil
            Task { await refresh() }
        }
    }
    public private(set) var branches: [GitBranch] = []
    /// A history filter never changes the checkout, even when the branch is active in a sibling worktree.
    public var previewedBranch: GitBranch? {
        guard case .branch(let name) = logScope, !tags.contains(name) else { return nil }
        return branches.first { $0.name == name && !$0.isCurrent }
    }
    public private(set) var defaultBranch: String?
    public private(set) var state = GitState()
    /// The Log: commits newest first with their graph, for `logScope`.
    public private(set) var log: [GitLogEntry] = []
    public private(set) var graph: [GitGraphRow] = []
    public var logScope = GitLogScope.all {
        didSet { if oldValue != logScope, !changingRoot { Task { await refresh() } } }
    }
    /// While the repository changes: its own read follows, the scope's reset reads nothing.
    @ObservationIgnored private var historyScopes: [String: GitLogScope] = [:]
    @ObservationIgnored private var changingRoot = false
    public private(set) var stashes: [GitStash] = []
    public private(set) var tags: [String] = []
    /// Every repository's branch and ahead/behind, by root, for the lists of the project's repositories.
    public private(set) var summaries: [String: GitSummary] = [:]
    /// True until the first log of a repository has been read.
    public private(set) var loadingLog = false
    /// The Commit and Push windows, shown over the project page so the Changes panel and the Git page both open them.
    public var showsCommit = false
    /// The Git page's two sides: what is changed now, with the commit, and the history with the branches. One page
    /// (the user, 2026-12-14: "the diff apart from Git again — they are the same thing").
    public enum Part: String { case changes, history }
    public var part = Part.changes
    /// Whether Git's tab is among the code's tabs.
    public var showsPage = false
    public var showsPush = false
    /// What the Git tab shows and asks, set from the branches in the side panel too: the stashes instead of the
    /// log, a name to ask for, a base to rebase onto interactively, the Stash Changes window.
    public var showsStashes = false
    public var naming: GitNaming?
    /// The conflicted file whose Merge… window is open: from the banner, or from the file's diff.
    public var settling: String?
    public var interactiveBase: String?
    public var showsStashSheet = false

    /// The most commits the Log reads.
    public static let logLimit = 5000
    /// What is running now, as a title; nil when idle.
    public private(set) var busy: String?
    public var error: String?
    /// Called after anything that changes the working copy, so the Changes panel reads it again.
    public var changed: () -> Void = {}
    private var host: (any ProjectHost)?
    /// Which host the page reads on, and a count of the project's moves to another: an answer, or an error, of a read
    /// or an action begun on the last host isn't shown over the new one (the same folders on a sandbox are another
    /// repository).
    @ObservationIgnored private var hostIdentity: String?
    @ObservationIgnored private var hostMoves = Freshness()

    public var repository: GitRepository? {
        guard let host, let root else { return nil }
        return GitRepository(root: root, host: host)
    }

    /// Another repository of the project, on the same host.
    public func repository(at root: String) -> GitRepository? {
        guard let host, roots.contains(root) else { return nil }
        return GitRepository(root: root, host: host)
    }

    /// Reads everything again after work done on several repositories at once.
    public func reload() async {
        await refresh()
        await refreshSummaries()
        changed()
    }

    /// Follow external checkouts while the Git page is open. Git resolves the per-worktree HEAD
    /// (the project's .git can itself be a file). No subprocess is needed for subsequent checks.
    public var localRoot: String? { host is LocalHost ? root : nil }

    public func observeLocalHead() async {
        guard let folder = localRoot, let host,
              let result = try? await host.run("git rev-parse --path-format=absolute --git-path HEAD",
                                               in: folder, timeout: .seconds(10)), result.status == 0 else { return }
        let path = result.output.trimmingCharacters(in: .newlines)
        var previous: Data?
        while !Task.isCancelled, folder == localRoot {
            if busy == nil, !loadingLog, let data = try? await host.read(path), !Task.isCancelled, folder == localRoot,
               data != previous {
                let ref = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
                let prefix = "ref: refs/heads/"
                let branch = ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : nil
                if branch != state.branch || (branch == nil && previous != nil) {
                    await reload()
                }
                previous = data
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    public var removable: [GitBranch] { GitRepository.removable(branches, defaultBranch: defaultBranch) }

    public func configure(host: any ProjectHost, roots: [String]) {
        let moved = hostIdentity != nil && hostIdentity != host.identity
        hostIdentity = host.identity
        self.host = host
        self.roots = roots
        historyScopes = historyScopes.filter { roots.contains($0.key) }
        if moved {
            historyScopes.removeAll()
            changingRoot = true
            logScope = .all
            showsStashes = false
            changingRoot = false
            hostMoves.invalidate()
            reads.invalidate()
            summaryReads.invalidate()
            loadingLog = false
            busy = nil
            log = []
            graph = []
            branches = []
            state = GitState()
            stashes = []
            tags = []
            defaultBranch = nil
            summaries = [:]
            error = nil
        }
        let saved = selectionKey.flatMap { UserDefaults.standard.string(forKey: $0) }
        let preferred = followsFiles ? nil : (saved ?? root)
        if let preferred, !roots.isEmpty, !roots.contains(preferred) { resumeFollowingFiles() }
        let next = [preferred, root].compactMap { $0 }.first(where: roots.contains) ?? roots.first
        if root != next { root = next } else { Task { await refresh() } }
        Task { await refreshSummaries() }
        startFetching()
    }

    /// Minutes between fetches of every remote, set in Settings → Git; 0 is never.
    public static let fetchMinutesKey = "GitFetchMinutes"
    @ObservationIgnored private var fetching: Task<Void, Never>?

    /// Fetches every repository's remotes now and then, as Settings says, so "behind" shows without a Fetch by
    /// hand. Quietly: a fetch that fails (no network, a key that asks) just waits for the next time.
    private func startFetching() {
        guard fetching == nil else { return }
        fetching = Task { [weak self] in
            while !Task.isCancelled {
                guard (try? await Task.sleep(for: .seconds(60))) != nil else { return }
                guard let self else { return }
                let minutes = UserDefaults.standard.integer(forKey: Self.fetchMinutesKey)
                guard minutes > 0, let host = self.host, self.busy == nil else { continue }
                if let last = self.lastFetch, Date.now.timeIntervalSince(last) < Double(minutes * 60) { continue }
                self.lastFetch = .now
                for root in self.roots {
                    try? await GitRepository(root: root, host: host).fetch()
                }
                await self.refreshSummaries()
                if self.busy == nil { await self.refresh() }
            }
        }
    }

    @ObservationIgnored private var lastFetch: Date?

    /// Reads every repository's summary at once. A repository whose read fails this time (git busy with another
    /// command, a read cut short) keeps the summary it had, or the Git page would leave the header for a moment.
    public func refreshSummaries() async {
        guard let host else { return }
        let ticket = summaryReads.begin()
        let moves = hostMoves.latest
        let roots = roots
        let known = summaries
        let read = await withTaskGroup(of: (String, GitSummary?).self) { group in
            for root in roots {
                group.addTask { (root, try? await GitRepository(root: root, host: host).summary()) }
            }
            var read: [String: GitSummary] = [:]
            for await (root, summary) in group {
                if let summary = summary ?? known[root] { read[root] = summary }
            }
            return read
        }
        // An older read ending after a newer one — a fetch's, a commit's — doesn't put back what was before it.
        guard summaryReads.isLatest(ticket), hostMoves.isLatest(moves), roots == self.roots else { return }
        if read != summaries { summaries = read }
    }
    @ObservationIgnored private var summaryReads = Freshness()

    /// Commit, then Push once the Commit window has gone.
    public func pushAfterCommit() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            showsPush = true
        }
    }

    /// Bumped by each read: only the newest is shown. Reads of two repositories, or of two branches' logs, end in
    /// any order, and an older one ending last showed what was no longer picked (@architect, 2026-12-15).
    @ObservationIgnored private var reads = Freshness()

    public func refresh() async {
        guard let repository else { return }
        let ticket = reads.begin()
        let scope = logScope
        // Another repository or log picked meanwhile, or a newer read begun: this one isn't shown over it.
        func current() -> Bool { reads.isLatest(ticket) && repository.root == root && scope == logScope }
        if log.isEmpty { loadingLog = true }
        // Only the newest read takes the spinner away: an older one ending first hid it while the log was still read.
        defer { if reads.isLatest(ticket) { loadingLog = false } }
        do {
            async let branches = repository.branches()
            async let state = repository.state()
            async let log = repository.log(scope, limit: Self.logLimit)
            async let stashes = repository.stashes()
            async let tags = repository.tags()
            let read = (try await branches, try await state, try await log)
            let more = ((try? await stashes) ?? [], (try? await tags) ?? [])
            let defaultBranch = try? await repository.defaultBranch()
            guard current() else { return }
            // All at once: the page never shows one repository's branches with another's state.
            self.branches = read.0
            self.state = read.1
            if read.2 != self.log {
                self.log = read.2
                graph = GitGraphRow.layout(read.2)
            }
            self.stashes = more.0
            self.tags = more.1
            self.defaultBranch = defaultBranch
        } catch is CancellationError {
            // Read again elsewhere — another repository, Git left: nothing went wrong.
        } catch {
            guard !Task.isCancelled, current() else { return }
            // The branch the log was kept to is gone — deleted, or another repository's: all branches instead.
            if case .branch = logScope, "\(error)".lowercased().contains("revision") {
                logScope = .all
                return
            }
            self.error = error.localizedDescription
        }
    }

    /// Opens the Commit window on a repository of the project.
    public func showCommit(in root: String) {
        if roots.contains(root), self.root != root { self.root = root }
        showsCommit = true
    }

    /// Runs `action` on every repository in turn — those `skips` leaves out aside — then reads everything again;
    /// what failed is listed by repository.
    public func performAll(_ title: @escaping (_ done: Int, _ total: Int) -> String, skips: @escaping (GitSummary?) -> Bool = { _ in false },
                    _ action: @escaping @Sendable (GitRepository) async throws -> Void) {
        guard let host else {
            error = Self.unreachable
            return
        }
        guard busy == nil else {
            error = Self.stillBusy
            return
        }
        error = nil
        let roots = roots
        let moves = hostMoves.latest
        Task {
            var failures: [String] = []
            for (index, root) in roots.enumerated() {
                guard hostMoves.isLatest(moves) else { return }
                busy = title(index + 1, roots.count)
                if skips(summaries[root]) { continue }
                do {
                    try await action(GitRepository(root: root, host: host))
                } catch {
                    failures.append("\((root as NSString).lastPathComponent): \(error.localizedDescription)")
                }
            }
            // The project moved to another host meanwhile: what the last one answered isn't shown on this one.
            guard hostMoves.isLatest(moves) else { return }
            busy = nil
            if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
            await refresh()
            await refreshSummaries()
            changed()
        }
    }

    static var unreachable: String { String(localized: "The repository can’t be reached: nothing was done.") }
    static var stillBusy: String { String(localized: "Git is still busy with another operation: try again when it ends.") }

    /// Runs `action` on the repository (the page's, or `root`, another of the project's), then reads everything again;
    /// a failure shows in the tab. One that can't start — no repository, git busy — is said, not dropped.
    public func perform(_ title: String, in root: String? = nil, _ action: @escaping @Sendable (GitRepository) async throws -> Void) {
        guard let repository = root.map({ repository(at: $0) }) ?? repository else {
            error = Self.unreachable
            return
        }
        guard busy == nil else {
            error = Self.stillBusy
            return
        }
        busy = title
        error = nil
        let moves = hostMoves.latest
        Task {
            var failure: String?
            do { try await action(repository) } catch { failure = error.localizedDescription }
            guard hostMoves.isLatest(moves) else { return }
            busy = nil
            if let failure { self.error = failure }
            await refresh()
            await refreshSummaries()
            changed()
        }
    }
}

/// A name the Git page asks for: a new branch's, a branch renamed, a branch made from a stash.
public struct GitNaming: Identifiable {
    public init(kind: Kind) { self.kind = kind }
    public enum Kind { case newBranch(from: String?), rename(String), fromStash(GitStash) }
    public let kind: Kind
    public var id: String {
        switch kind {
        case .newBranch(let from): "new-\(from ?? "")"
        case .rename(let name): "rename-\(name)"
        case .fromStash(let stash): "stash-\(stash.hash)"
        }
    }
}
