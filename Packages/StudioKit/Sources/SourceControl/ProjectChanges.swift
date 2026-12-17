import Foundation
import CodeEditing
import Environments
import Observation

/// What has changed in the project's repositories on its host, and the diff shown — kept with the workspace
/// and read again after each agent's turn.
@MainActor
@Observable
public final class ProjectChanges {
    public init() {}

    public struct Repository: Identifiable {
        public let root: String
        public var files: [ChangedFile] = []
        public var error: String?
        public var id: String { root }
        public var name: String { (root as NSString).lastPathComponent }
    }

    public struct Shown: Equatable {
        public let root: String
        public let file: ChangedFile
        public var diff: FileDiff?
        public var error: String?
        /// The old and the new file's colours, line by line, once worked out.
        public var oldColours: [[SyntaxRun]]?
        public var newColours: [[SyntaxRun]]?

        /// The file's path on the project's host, as agents' tools take it.
        public var fullPath: String {
            (root as NSString).appendingPathComponent(file.path)
        }
    }

    public private(set) var repositories: [Repository] = []
    @ObservationIgnored public private(set) var refreshCount = 0
    public private(set) var isLoading = false
    public private(set) var shown: Shown?
    private var host: (any ProjectHost)?
    /// Which host the changes were read on: another one — the project moved to a sandbox, the same folders — starts
    /// with nothing shown rather than the other host's changes.
    @ObservationIgnored private var hostIdentity = ""
    /// Begun anew by each host: a read or an action's answer from the last one is dropped.
    @ObservationIgnored private var hosts = Freshness()

    public var count: Int { repositories.reduce(0) { $0 + $1.files.count } }

    /// The change of the file at a full path on the host, with the root of the repository that holds it — the
    /// innermost one when repositories nest; nil for a file with no change. What the file tree's, the tab's and the
    /// editor's "Show the Diff" ask for.
    public func change(at path: String) -> (root: String, file: ChangedFile)? {
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        let path = trimmed(path)
        var found: (root: String, file: ChangedFile)?
        var length = -1
        for repository in repositories {
            let root = trimmed(repository.root)
            guard root.count > length, path.hasPrefix(root + "/") else { continue }
            let relative = String(path.dropFirst(root.count + 1))
            guard let file = repository.files.first(where: { $0.path == relative }) else { continue }
            found = (repository.root, file)
            length = root.count
        }
        return found
    }

    /// Where to read from, once the repositories' folders on the host are known.
    public func configure(host: any ProjectHost, roots: [String]) {
        self.host = host
        if host.identity != hostIdentity {
            hostIdentity = host.identity
            hosts.invalidate()
            repositories = roots.map { Repository(root: $0) }
            shown = nil
            decorations = GitDecorations()
            actionErrors = [:]
            isLoading = false
            readAgain = nil
        } else if repositories.map(\.root) != roots {
            repositories = roots.map { Repository(root: $0) }
        }
        refresh()
    }

    /// The file tree's colours and letters, worked out once per read.
    public private(set) var decorations = GitDecorations()
    /// A read asked for while one runs: done once that one ends, so a save just then isn't missed; whether it
    /// reads the shown diff again too.
    private var readAgain: Bool?

    /// Reads the repositories' changes again, and the diff shown; `quietly`, as the tree's periodic read, the diff
    /// only when a file's change came or went.
    public func refresh(quietly: Bool = false) {
        guard let host, !repositories.isEmpty else { return }
        guard !isLoading else {
            readAgain = (readAgain ?? false) || !quietly
            return
        }
        isLoading = true
        refreshCount += 1
        let generation = hosts.latest
        Task {
            let before = repositories.map(\.files)
            var ignored: [String: [String]] = [:]
            // Read into a copy and set once: each repository set alone redrew the project page again.
            var read = repositories
            for index in read.indices {
                let root = read[index].root
                do {
                    read[index].files = try await GitChanges.files(in: root, on: host)
                    read[index].error = nil
                    ignored[root] = (try? await GitChanges.ignored(in: root, on: host)) ?? []
                } catch {
                    read[index].files = []
                    read[index].error = error.localizedDescription
                }
            }
            // Another host meanwhile: its own read runs, this one is dropped.
            guard hosts.isLatest(generation) else { return }
            // The roots may have changed while reading: then the read is dropped and done again.
            if read.map(\.root) == repositories.map(\.root) {
                if read.map(\.files) != before || read.map(\.error) != repositories.map(\.error) { repositories = read }
            } else {
                readAgain = readAgain ?? true
            }
            // Thousands of ignored paths make the marks: worked out away from the main thread.
            let lists = repositories.map { (root: $0.root, files: $0.files) }
            let marks = await Task.detached(priority: .utility) { GitDecorations(lists, ignored: ignored) }.value
            guard hosts.isLatest(generation) else { return }
            if marks != decorations { decorations = marks }
            isLoading = false
            if let shown, !all.contains(where: { $0.root == shown.root && $0.file.path == shown.file.path }) {
                // Committed or rolled back: the diff goes on to a file that is still changed, or goes.
                self.shown = nil
                showFirst()
            } else if let shown, !quietly || repositories.map(\.files) != before {
                await load(shown.file, in: shown.root)
            }
            if let again = readAgain {
                readAgain = nil
                refresh(quietly: !again)
            }
        }
    }

    /// Counts the asks to show a diff: the page brings the diff's tab forward on each, the same file's too.
    public private(set) var asked = 0

    /// Bumped when the shown diff or its colours change: the diff's text is laid out again on that, not on every
    /// redraw of the page, which compared every line of it.
    public private(set) var diffRevision = 0
    /// The file being read for the diff: a click and the list's change of selection both asked for the same one,
    /// so it was read and laid out twice (the user, 2026-12-14: the diff lagged picking files).
    private var reading: String?

    public func show(_ file: ChangedFile, in root: String) {
        if !fileFilter.isEmpty && matching([file]).isEmpty { fileFilter = "" }
        let key = root + "\u{0}" + file.path
        // Asked twice while it is read — a click and the list's selection — it is read once; but the diff stepped
        // to another file meanwhile comes back.
        guard reading != key || shown?.root != root || shown?.file.path != file.path else { return }
        asked += 1
        // The same file again keeps what is read while it is read anew: no flash of an empty page.
        if shown?.root != root || shown?.file.path != file.path { shown = Shown(root: root, file: file) }
        reading = key
        Task {
            await load(file, in: root)
            if reading == key { reading = nil }
        }
    }

    public func closeDiff() {
        shown = nil
    }

    public var fileFilter = "" {
        didSet {
            guard oldValue != fileFilter else { return }
            if let shown, matching([shown.file]).isEmpty { self.shown = nil }
            showFirst()
        }
    }

    public func matching(_ files: [ChangedFile]) -> [ChangedFile] {
        let words = fileFilter.lowercased().split(separator: " ")
        guard !words.isEmpty else { return files }
        return files.filter { file in
            let path = file.path.lowercased()
            return words.allSatisfy { path.contains($0) }
        }
    }

    /// The repository Git works with, whose changes the Git page lists and steps through; nil for all of them.
    /// Set by the page from Git's repository: the files and the branch beside the project's name are about one
    /// repository, and its changes were shown with another's (the user, 2026-12-14).
    public var scope: String? {
        didSet {
            guard scope != oldValue else { return }
            fileFilter = ""
            if let shown, let scope, shown.root != scope { self.shown = nil }
            showFirst()
        }
    }

    /// Every changed file with its repository, in the list's order, of the repository in scope.
    private var all: [(root: String, file: ChangedFile)] {
        repositories.filter { scope == nil || $0.root == scope }.flatMap { repository in matching(repository.files).map { (repository.root, $0) } }
    }

    /// Where the shown file stands among the changed ones, from 0.
    public var position: (index: Int, count: Int)? {
        let all = all
        guard let shown, let index = all.firstIndex(where: { $0.root == shown.root && $0.file.path == shown.file.path }) else { return nil }
        return (index, all.count)
    }

    /// The next changed file's diff, or the one before; round from the last to the first.
    public func step(_ by: Int) {
        let all = all
        guard all.count > 1, let shown = self.shown,
              let index = all.firstIndex(where: { $0.root == shown.root && $0.file.path == shown.file.path }) else { return }
        let next = all[(index + (by % all.count) + all.count) % all.count]
        show(next.file, in: next.root)
    }

    /// With no diff shown, the first changed file's: the Changes side never stands empty while something is changed.
    public func showFirst() {
        guard shown == nil, let first = all.first else { return }
        shown = Shown(root: first.root, file: first.file)
        Task { await load(first.file, in: first.root) }
    }

    /// What went wrong with the last stage, unstage or revert, by repository: rolling back files of two at once,
    /// the second's success hid the first's failure (@architect, 2026-12-15).
    private var actionErrors: [String: String] = [:]

    /// What went wrong, each repository's on its own line when there are several.
    public var actionError: String? {
        guard !actionErrors.isEmpty else { return nil }
        if actionErrors.count == 1, let only = actionErrors.values.first { return only }
        return actionErrors.sorted { $0.key < $1.key }.map { "\(($0.key as NSString).lastPathComponent): \($0.value)" }.joined(separator: "\n")
    }

    /// The error read, or no longer of interest (a commit went through).
    public func dismissActionError() { actionErrors = [:] }

    /// Accepts the shown change into the index, or takes it back out. A file in conflict isn't put in: `git add`
    /// would take it as settled, its conflict markers and all — it is settled on Git's page (Merge…, Yours, Theirs).
    public func toggleStaged(_ file: ChangedFile, in root: String) {
        guard file.kind != .conflicted else { return }
        perform(root) { host in
            if file.isStaged { try await GitChanges.unstage(file, in: root, on: host) } else { try await GitChanges.stage(file, in: root, on: host) }
        }
    }

    /// Accepts every change of a repository not accepted yet.
    public func stageAll(in root: String) {
        let pending = repositories.first { $0.root == root }?.files.filter { !$0.isStaged && $0.kind != .conflicted } ?? []
        perform(root) { host in
            try await GitChanges.stage(pending, in: root, on: host)
        }
    }

    /// Takes every accepted change of a repository back out of the index.
    public func unstageAll(in root: String) {
        let staged = repositories.first { $0.root == root }?.files.filter(\.isStaged) ?? []
        perform(root) { host in
            try await GitChanges.unstage(staged, in: root, on: host)
        }
    }

    /// Puts these files in the commit, or takes them out, in one git call.
    public func setStaged(_ staged: Bool, _ files: [ChangedFile], in root: String) {
        let changing = files.filter { $0.isStaged != staged && $0.kind != .conflicted }
        guard !changing.isEmpty else { return }
        perform(root) { host in
            if staged { try await GitChanges.stage(changing, in: root, on: host) } else { try await GitChanges.unstage(changing, in: root, on: host) }
        }
    }

    /// Throws these changes away, one after another: git's index takes one writer at a time.
    public func revert(_ files: [ChangedFile], in root: String) {
        if let shown, shown.root == root, files.contains(where: { $0.path == shown.file.path }) { self.shown = nil }
        perform(root) { host in
            for file in files { try await GitChanges.revert(file, in: root, on: host) }
        }
    }

    /// Throws the change away, and the diff with it.
    public func revert(_ file: ChangedFile, in root: String) {
        if shown?.root == root, shown?.file.path == file.path { shown = nil }
        perform(root) { host in try await GitChanges.revert(file, in: root, on: host) }
    }

    /// Each repository's last stage, unstage or rollback asked for: the next one there waits for it. Git's index takes
    /// one writer at a time, and two at once ran in any order or failed on its lock; another repository's index is
    /// its own, so its actions don't wait (@architect, 2026-12-15).
    @ObservationIgnored private var lastActions: [String: Task<Void, Never>] = [:]

    private func perform(_ root: String, _ action: @escaping (any ProjectHost) async throws -> Void) {
        guard let host else { return }
        let generation = hosts.latest
        let previous = lastActions[root]
        lastActions[root] = Task {
            await previous?.value
            // The project moved to another host meanwhile: what was asked on the last one isn't done on it.
            guard hosts.isLatest(generation) else { return }
            do {
                try await action(host)
                guard hosts.isLatest(generation) else { return }
                actionErrors[root] = nil
            } catch {
                guard hosts.isLatest(generation) else { return }
                actionErrors[root] = error.localizedDescription
            }
            refresh()
        }
    }

    /// Bumped by each read of the diff: of two reads of the same file the newer one is shown, whichever ends last —
    /// an older one ending after it showed the file as it was (@architect, 2026-12-15).
    @ObservationIgnored private var loads = Freshness()

    private func load(_ file: ChangedFile, in root: String) async {
        guard let host else { return }
        let ticket = loads.begin()
        // The file may have been committed or reverted since.
        let current = repositories.first { $0.root == root }?.files.first { $0.path == file.path } ?? file
        do {
            let diff = try await GitChanges.diff(of: current, in: root, on: host)
            guard loads.isLatest(ticket), shown?.root == root, shown?.file.path == file.path else { return }
            // The periodic read finding the same diff keeps what is drawn and its colours.
            if let before = shown, before.diff == diff, before.oldColours != nil || before.newColours != nil {
                var same = Shown(root: root, file: current, diff: diff)
                same.oldColours = before.oldColours
                same.newColours = before.newColours
                shown = same
                return
            }
            shown = Shown(root: root, file: current, diff: diff)
            diffRevision += 1
            guard !diff.isBinary else { return }
            // Colours come a moment later: both versions are read and parsed off the main actor.
            let versions = await GitChanges.versions(of: current, in: root, on: host)
            let url = URL(filePath: current.path)
            let (old, new) = await Task.detached {
                (versions.old.map { SyntaxHighlighter.lines(of: $0, url: url) }, versions.new.map { SyntaxHighlighter.lines(of: $0, url: url) })
            }.value
            if loads.isLatest(ticket), shown?.root == root, shown?.file.path == file.path, shown?.diff == diff {
                shown?.oldColours = old
                shown?.newColours = new
                diffRevision += 1
            }
        } catch {
            if loads.isLatest(ticket), shown?.root == root, shown?.file.path == file.path { shown?.error = error.localizedDescription }
        }
    }
}
