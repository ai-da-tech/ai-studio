import Foundation

/// A commit as the Log lists it: its parents for the graph and the branches and tags pointing at it.
public struct GitLogEntry: Hashable, Sendable, Identifiable {
    public let hash: String
    public let parents: [String]
    public let author: String
    public let email: String
    public let date: Date
    public let subject: String
    /// `HEAD -> main`, `origin/main`, `tag: v1.0`, as git decorates them.
    public let refs: [String]
    public var id: String { hash }
    public var short: String { String(hash.prefix(8)) }
    public var isMerge: Bool { parents.count > 1 }

    public init(hash: String, parents: [String], author: String, email: String = "", date: Date, subject: String, refs: [String] = []) {
        self.hash = hash
        self.parents = parents
        self.author = author
        self.email = email
        self.date = date
        self.subject = subject
        self.refs = refs
    }
}

/// Which commits the Log shows.
public enum GitLogScope: Hashable, Sendable {
    /// Every local and remote branch and tag.
    case all
    case current
    case branch(String)
}

/// A file a commit changed.
public struct GitCommitFile: Hashable, Sendable, Identifiable {
    public let path: String
    public let oldPath: String?
    public let kind: ChangedFile.Kind
    public var id: String { path }

    public init(path: String, oldPath: String? = nil, kind: ChangedFile.Kind) {
        self.path = path
        self.oldPath = oldPath
        self.kind = kind
    }
}

/// What the Log's details show for a commit.
public struct GitCommitDetails: Sendable, Equatable {
    public let message: String
    public let files: [GitCommitFile]
}

/// How `reset` moves the current branch, as JetBrains offers it.
public enum GitResetMode: String, Sendable, CaseIterable {
    /// The changes since stay staged.
    case soft
    /// The changes since stay in the working copy, unstaged.
    case mixed
    /// The changes since and local changes are thrown away.
    case hard
    /// The changes since are thrown away, local changes kept; stops when they touch the same files.
    case keep
}

/// Where Push sends the current branch.
public struct GitPushTarget: Sendable, Equatable {
    public let branch: String
    public var remote: String
    public var remoteBranch: String
    /// Whether the branch already tracks this remote branch; Push sets it up otherwise.
    public let tracks: Bool

    public init(branch: String, remote: String, remoteBranch: String, tracks: Bool) {
        self.branch = branch
        self.remote = remote
        self.remoteBranch = remoteBranch
        self.tracks = tracks
    }
}

/// The lanes of the Log's graph for one row: where the commit's dot is and the lines through the row, each
/// from a lane at the row's top (or middle) to a lane at its middle (or bottom). Lanes keep their place while
/// they live, so a line never jumps sideways except where branches fork or join.
public struct GitGraphRow: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public enum Half: Sendable { case top, bottom }
        public let half: Half
        public let from: Int
        public let to: Int
        /// An index into the palette; a lane keeps its colour.
        public let color: Int
    }

    public let column: Int
    public let color: Int
    public let lines: [Line]
    /// Lanes the row needs, for its width.
    public var width: Int { max(column, lines.map { max($0.from, $0.to) }.max() ?? 0) + 1 }

    /// The rows for commits listed children before parents (`git log --topo-order`).
    public static func layout(_ entries: [GitLogEntry]) -> [GitGraphRow] {
        struct Lane { let hash: String; let color: Int }
        var lanes: [Lane?] = []
        var nextColor = 0
        func newColor() -> Int { defer { nextColor += 1 }; return nextColor }
        func freeSlot() -> Int {
            if let slot = lanes.firstIndex(where: { $0 == nil }) { return slot }
            lanes.append(nil)
            return lanes.count - 1
        }

        var rows: [GitGraphRow] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            let incoming = lanes
            let matching = incoming.indices.filter { incoming[$0]?.hash == entry.hash }
            let column: Int, color: Int
            if let first = matching.first, let lane = incoming[first] {
                column = first
                color = lane.color
            } else {
                column = freeSlot()
                color = newColor()
            }
            var lines: [Line] = []
            for (index, lane) in incoming.enumerated() {
                guard let lane else { continue }
                lines.append(Line(half: .top, from: index, to: lane.hash == entry.hash ? column : index, color: lane.color))
            }
            for index in matching { lanes[index] = nil }

            // The first parent carries on in the commit's lane; others join a lane expecting them or start one.
            var targets: [(column: Int, color: Int)] = []
            for (number, parent) in entry.parents.enumerated() {
                if number == 0 {
                    // Even when another lane waits for the same parent: the branch runs straight and they meet there.
                    lanes[column] = Lane(hash: parent, color: color)
                    targets.append((column, color))
                } else if let existing = lanes.firstIndex(where: { $0?.hash == parent }), let lane = lanes[existing] {
                    targets.append((existing, lane.color))
                } else {
                    let slot = freeSlot()
                    let lane = Lane(hash: parent, color: newColor())
                    lanes[slot] = lane
                    targets.append((slot, lane.color))
                }
            }
            for (index, lane) in lanes.enumerated() {
                guard let lane, index != column, let before = incoming.indices.contains(index) ? incoming[index] : nil,
                      before.hash == lane.hash else { continue }
                lines.append(Line(half: .bottom, from: index, to: index, color: lane.color))
            }
            for target in targets {
                lines.append(Line(half: .bottom, from: column, to: target.column, color: target.color))
            }
            while let last = lanes.last, last == nil { lanes.removeLast() }
            rows.append(GitGraphRow(column: column, color: color, lines: lines))
        }
        return rows
    }
}

extension GitRepository {
    static let logFormat = "%H%x00%P%x00%an%x00%ae%x00%ct%x00%D%x00%s"

    // MARK: Log

    /// Commits newest first, children before their parents, at most `limit`.
    public func log(_ scope: GitLogScope = .all, limit: Int = 1000) async throws -> [GitLogEntry] {
        let revisions = switch scope {
        // Not `--all`: that takes the stash in.
        case .all: "--branches --remotes --tags HEAD"
        case .current: "HEAD"
        case .branch(let name): Shell.quote(name)
        }
        // A repository without commits has nothing to show rather than an error.
        guard (try? await git("rev-parse -q --verify HEAD")) != nil else { return [] }
        let output = try await gitLarge("log --topo-order --max-count=\(limit) --format=\(Shell.quote(Self.logFormat)) \(revisions) --")
        return Self.parseLog(output)
    }

    /// A commit's whole message and the files it changed against its first parent.
    public func details(of entry: GitLogEntry) async throws -> GitCommitDetails {
        let hash = Shell.quote(entry.hash)
        let message = try await git("show -s --format=%B \(hash)").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = if let parent = entry.parents.first {
            try await gitLarge("diff --name-status -z -M \(Shell.quote(parent)) \(hash)")
        } else {
            try await gitLarge("diff-tree --root -r -M --no-commit-id --name-status -z \(hash)")
        }
        return GitCommitDetails(message: message, files: Self.parseNameStatus(files))
    }

    /// What a commit changed in one file, against its first parent.
    public func diff(of file: GitCommitFile, in entry: GitLogEntry) async throws -> FileDiff {
        let paths = ([file.oldPath].compactMap { $0 } + [file.path]).map(Shell.quote).joined(separator: " ")
        let output = if let parent = entry.parents.first {
            try await gitLarge("diff --no-color --no-ext-diff -M \(Shell.quote(parent)) \(Shell.quote(entry.hash)) -- \(paths)")
        } else {
            try await gitLarge("show --no-color --no-ext-diff --format= \(Shell.quote(entry.hash)) -- \(paths)")
        }
        return GitChanges.parseDiff(output)
    }

    /// Whether `commit` is in `of`'s history, the commit itself included.
    public func isAncestor(_ commit: String, of descendant: String = "HEAD") async -> Bool {
        (try? await git("merge-base --is-ancestor \(Shell.quote(commit)) \(Shell.quote(descendant))")) != nil
    }

    // MARK: Commit actions

    /// Checks a commit out without a branch (detached HEAD).
    public func checkoutRevision(_ hash: String) async throws {
        _ = try await git("checkout --detach \(Shell.quote(hash))")
    }

    /// Applies the commit on the current branch; a merge commit as against its first parent. Stopping on
    /// conflicts isn't an error.
    public func cherryPick(_ entry: GitLogEntry) async throws {
        try await stoppable("cherry-pick\(entry.isMerge ? " -m 1" : "") \(Shell.quote(entry.hash))")
    }

    /// Adds a commit undoing this one.
    public func revert(_ entry: GitLogEntry) async throws {
        try await stoppable("revert --no-edit\(entry.isMerge ? " -m 1" : "") \(Shell.quote(entry.hash))")
    }

    /// Moves the current branch to the commit.
    public func reset(to hash: String, mode: GitResetMode) async throws {
        _ = try await git("reset --\(mode.rawValue) \(Shell.quote(hash))")
    }

    // MARK: Push

    public func remotes() async throws -> [String] {
        Self.lines(try await git("remote"))
    }

    /// Where the current branch goes: its upstream, else a branch of the same name on `origin` (or the only
    /// remote). Nil on a detached HEAD or without remotes.
    public func pushTarget() async throws -> GitPushTarget? {
        guard let branch = try? await git("symbolic-ref -q --short HEAD").trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty else { return nil }
        let remote = (try? await git("config --get \(Shell.quote("branch.\(branch).remote"))"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let merge = (try? await git("config --get \(Shell.quote("branch.\(branch).merge"))"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let remote, !remote.isEmpty, remote != ".", let merge, merge.hasPrefix("refs/heads/") {
            return GitPushTarget(branch: branch, remote: remote, remoteBranch: String(merge.dropFirst("refs/heads/".count)), tracks: true)
        }
        let all = try await remotes()
        guard let chosen = all.contains("origin") ? "origin" : all.first else { return nil }
        return GitPushTarget(branch: branch, remote: chosen, remoteBranch: branch, tracks: false)
    }

    /// The commits Push would send: those the remote branch hasn't, or for a new one those on no remote yet.
    public func outgoing(to target: GitPushTarget, limit: Int = 500) async throws -> [GitLogEntry] {
        let remoteRef = "refs/remotes/\(target.remote)/\(target.remoteBranch)"
        let exists = (try? await git("rev-parse -q --verify \(Shell.quote(remoteRef))")) != nil
        let range = exists ? "\(Shell.quote(remoteRef))..HEAD" : "HEAD --not --remotes"
        return Self.parseLog(try await gitLarge("log --topo-order --max-count=\(limit) --format=\(Shell.quote(Self.logFormat)) \(range) --"))
    }

    /// Pushes the current branch, setting it to track the remote branch when it doesn't yet. `force` replaces
    /// the remote branch only if it is still where this repository last saw it (`--force-with-lease`).
    public func push(to target: GitPushTarget, force: Bool = false, tags: Bool = false) async throws {
        var arguments = "push --porcelain"
        if !target.tracks { arguments += " --set-upstream" }
        if force { arguments += " --force-with-lease" }
        if tags { arguments += " --follow-tags" }
        arguments += " \(Shell.quote(target.remote)) \(Shell.quote("HEAD:refs/heads/\(target.remoteBranch)"))"
        do {
            _ = try await git(arguments, timeout: .seconds(300))
        } catch let failure as HostFailure where !force && target.tracks && Self.isRejected(failure.message) {
            // The remote has commits this branch hasn't: rebased onto them (JetBrains' Update and Push), then
            // pushed again; conflicts stop it for settling first.
            try await update(rebasing: true)
            if let state = try? await state(), state.operation != nil {
                throw HostFailure(String(localized: "The remote had new commits; rebasing onto them stopped on conflicts. Settle them, then push again."))
            }
            _ = try await git(arguments, timeout: .seconds(300))
        }
    }

    /// Git refused a push because the remote branch moved on.
    static func isRejected(_ output: String) -> Bool {
        ["[rejected]", "non-fast-forward", "fetch first", "\t!\t"].contains { output.contains($0) }
    }

    // MARK: Parsing

    static func parseLog(_ output: String) -> [GitLogEntry] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 7, !fields[0].isEmpty else { return nil }
            return GitLogEntry(
                hash: fields[0], parents: fields[1].split(separator: " ").map(String.init),
                author: fields[2], email: fields[3], date: Date(timeIntervalSince1970: TimeInterval(fields[4]) ?? 0),
                subject: fields[6...].joined(separator: " "),
                // A remote's HEAD only repeats its default branch.
                refs: fields[5].isEmpty ? [] : fields[5].components(separatedBy: ", ").filter { !$0.hasSuffix("/HEAD") }
            )
        }
    }

    /// `--name-status -z`: a status, then the path, or for a rename or copy the old path and the new.
    static func parseNameStatus(_ output: String) -> [GitCommitFile] {
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        var files: [GitCommitFile] = []
        while let status = fields.popFirst()?.trimmingCharacters(in: .whitespacesAndNewlines), let letter = status.first {
            switch letter {
            case "R", "C":
                guard let old = fields.popFirst(), let new = fields.popFirst() else { return files }
                files.append(GitCommitFile(path: new, oldPath: old, kind: letter == "R" ? .renamed : .added))
            default:
                guard let path = fields.popFirst() else { return files }
                let kind: ChangedFile.Kind = switch letter {
                case "A": .added
                case "D": .deleted
                case "U": .conflicted
                default: .modified
                }
                files.append(GitCommitFile(path: path, kind: kind))
            }
        }
        return files
    }
}
