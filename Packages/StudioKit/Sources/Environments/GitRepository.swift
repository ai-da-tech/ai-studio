import Foundation

/// A branch, local or a remote's, with what JetBrains' Branches popup tells about it.
public struct GitBranch: Hashable, Sendable, Identifiable {
    /// `feature/x`, or `origin/feature/x` for a remote's.
    public let name: String
    public let isRemote: Bool
    public let isCurrent: Bool
    /// The branch it tracks, `origin/feature/x`.
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    /// It tracked a branch the remote no longer has: usually merged and deleted there.
    public let upstreamGone: Bool
    public let commit: String
    public let subject: String
    public let date: Date
    /// Its commits are all in the default branch.
    public var isMerged = false
    /// The folder of another worktree that has it checked out: git won't delete it, or check it out here.
    public var worktree: String?

    public var id: String { (isRemote ? "remotes/" : "heads/") + name }

    /// For a remote's branch: the remote and the branch's name there.
    public var remoteParts: (remote: String, branch: String)? {
        guard isRemote, let slash = name.firstIndex(of: "/") else { return nil }
        return (String(name[..<slash]), String(name[name.index(after: slash)...]))
    }

    public init(name: String, isRemote: Bool, isCurrent: Bool, upstream: String?, ahead: Int, behind: Int, upstreamGone: Bool,
                commit: String, subject: String, date: Date, isMerged: Bool = false, worktree: String? = nil) {
        self.name = name
        self.isRemote = isRemote
        self.isCurrent = isCurrent
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.upstreamGone = upstreamGone
        self.commit = commit
        self.subject = subject
        self.date = date
        self.isMerged = isMerged
        self.worktree = worktree
    }
}

/// A merge, rebase, cherry-pick or revert that stopped and waits: on conflicts, or on a commit to edit.
public enum GitOperation: String, Sendable, Equatable {
    case merge, rebase, cherryPick, revert

    var command: String {
        switch self {
        case .merge: "merge"
        case .rebase: "rebase"
        case .cherryPick: "cherry-pick"
        case .revert: "revert"
        }
    }

    /// Only a rebase, a cherry-pick and a revert can leave out the commit they stopped on.
    public var canSkip: Bool { self != .merge }
}

/// The side a conflict is settled for, named as JetBrains IDEs name them: Yours is what the user had — in a
/// rebase, their commit being replayed — Theirs is what came in.
public enum ConflictSide: Sendable {
    case yours, theirs
}

/// A conflicted file's three versions and what is in the working copy now; nil where a side has no file (added
/// on one side, deleted on the other).
public struct ConflictVersions: Sendable, Equatable {
    public let base: String?
    public let yours: String?
    public let theirs: String?
    public let working: String?

    public init(base: String?, yours: String?, theirs: String?, working: String?) {
        self.base = base
        self.yours = yours
        self.theirs = theirs
        self.working = working
    }
}

/// Where the repository is: the operation waiting, the files in conflict and — in a rebase — which commit of
/// how many it stopped on.
public struct GitState: Sendable, Equatable {
    public var branch: String?
    public var operation: GitOperation?
    public var conflicts: [String] = []
    /// The commit a rebase stopped on, `3 of 7`, and its subject.
    public var step: (done: Int, total: Int)?
    public var stoppedSubject: String?
    /// The branch or commit being rebased onto or merged in.
    public var incoming: String?

    public init(branch: String? = nil, operation: GitOperation? = nil, conflicts: [String] = []) {
        self.branch = branch
        self.operation = operation
        self.conflicts = conflicts
    }

    public static func == (lhs: GitState, rhs: GitState) -> Bool {
        lhs.branch == rhs.branch && lhs.operation == rhs.operation && lhs.conflicts == rhs.conflicts
            && lhs.step?.done == rhs.step?.done && lhs.step?.total == rhs.step?.total
            && lhs.stoppedSubject == rhs.stoppedSubject && lhs.incoming == rhs.incoming
    }
}

/// A commit as the interactive rebase lists it.
public struct GitCommit: Hashable, Sendable, Identifiable {
    public let hash: String
    public let subject: String
    public let author: String
    public let date: Date
    public var id: String { hash }

    public init(hash: String, subject: String, author: String, date: Date) {
        self.hash = hash
        self.subject = subject
        self.author = author
        self.date = date
    }
}

/// What an interactive rebase does with a commit.
public enum RebaseAction: String, Sendable, CaseIterable {
    case pick, reword, squash, fixup, drop
}

/// A line of an interactive rebase's plan, oldest commit first.
public struct RebaseStep: Hashable, Sendable, Identifiable {
    public var commit: GitCommit
    public var action: RebaseAction
    /// The new message for `reword`.
    public var message: String?
    public var id: String { commit.hash }

    public init(commit: GitCommit, action: RebaseAction = .pick, message: String? = nil) {
        self.commit = commit
        self.action = action
        self.message = message
    }
}

/// A repository on a project's host, worked with as JetBrains IDEs do: branches with what can go, checkout,
/// merge and rebase that put local changes aside and back, the operation that stopped and its conflicts.
/// Every command goes through the host it is given, so it works the same on this Mac, over SSH and in a sandbox.
public struct GitRepository: Sendable {
    public let root: String
    let host: any ProjectHost

    public init(root: String, host: any ProjectHost) {
        self.root = root
        self.host = host
    }

    // MARK: Branches

    static let branchFormat = ["%(refname)", "%(HEAD)", "%(upstream:short)", "%(upstream:track,nobracket)", "%(objectname)",
                               "%(committerdate:unix)", "%(worktreepath)", "%(subject)"].joined(separator: "%00")

    /// Local and remote branches, the current first, then by their last commit, newest first; each marked
    /// merged when the default branch has all its commits.
    public func branches() async throws -> [GitBranch] {
        let refs = try await git("for-each-ref --format=\(Shell.quote(Self.branchFormat)) refs/heads refs/remotes")
        var branches = Self.parseBranches(refs)
        if let base = try? await defaultBranch() {
            let merged = Set(Self.lines((try? await git("branch -a --merged \(Shell.quote(base)) --format='%(refname)'")) ?? ""))
            for index in branches.indices {
                let ref = (branches[index].isRemote ? "refs/remotes/" : "refs/heads/") + branches[index].name
                branches[index].isMerged = merged.contains(ref)
            }
        }
        return branches.sorted { ($0.isCurrent ? 1 : 0, $0.date) > ($1.isCurrent ? 1 : 0, $1.date) }
    }

    /// The branch work merges into: the remote's HEAD (`origin/main`), else a local main or master.
    public func defaultBranch() async throws -> String {
        if let remote = try? await git("symbolic-ref -q --short refs/remotes/origin/HEAD"), !remote.isEmpty {
            return remote.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for name in ["main", "master", "develop"] where (try? await git("rev-parse -q --verify refs/heads/\(name)")) != nil {
            return name
        }
        throw HostFailure(String(localized: "The repository has no main or master branch."))
    }

    /// Local branches that can go: merged into the default branch, or tracking one the remote deleted. Never the
    /// current branch or the default one.
    public static func removable(_ branches: [GitBranch], defaultBranch: String?) -> [GitBranch] {
        let base = defaultBranch.map { $0.hasPrefix("origin/") ? String($0.dropFirst("origin/".count)) : $0 }
        return branches.filter { branch in
            !branch.isRemote && !branch.isCurrent && branch.worktree == nil && branch.name != base && branch.name != defaultBranch
                && !["main", "master", "develop"].contains(branch.name) && (branch.isMerged || branch.upstreamGone)
        }
    }

    /// Deletes local branches; `force` for ones with commits the default branch hasn't (a squash-merged branch
    /// looks like that). Returns what wasn't deleted, with git's reason.
    public func deleteBranches(_ names: [String], force: Bool) async -> [(name: String, error: String)] {
        var failed: [(String, String)] = []
        let held = Dictionary(((try? await branches()) ?? []).compactMap { b in b.worktree.map { (b.name, $0) } }) { a, _ in a }
        for name in names {
            if let worktree = held[name] {
                failed.append((name, String(localized: "it is checked out in the worktree \(worktree); remove that worktree first")))
                continue
            }
            do { _ = try await git("branch \(force ? "-D" : "-d") -- \(Shell.quote(name))") } catch { failed.append((name, error.localizedDescription)) }
        }
        return failed
    }

    /// Deletes branches on their remote (`origin/feature/x`).
    public func deleteRemoteBranches(_ names: [String]) async -> [(name: String, error: String)] {
        var failed: [(String, String)] = []
        for name in names {
            guard let slash = name.firstIndex(of: "/") else { continue }
            let remote = String(name[..<slash]), branch = String(name[name.index(after: slash)...])
            do { _ = try await git("push \(Shell.quote(remote)) --delete \(Shell.quote(branch))", timeout: .seconds(120)) } catch { failed.append((name, error.localizedDescription)) }
        }
        return failed
    }

    /// Fetches every remote and forgets the branches they deleted.
    public func fetch() async throws {
        _ = try await git("fetch --all --prune", timeout: .seconds(300))
    }

    /// Checks a branch out, as JetBrains does. A remote's branch becomes a local one tracking it; where a local
    /// branch of that name is already there, that one is checked out and brought up to the remote's when it is
    /// only behind (a fast-forward), and set to track it when it tracked nothing. Local changes that would be
    /// overwritten are put aside and brought back (Smart Checkout). The current branch is left as it is.
    public func checkout(_ branch: GitBranch) async throws {
        var local = branch.name
        var fastForward: String?
        var track: String?
        if let parts = branch.remoteParts {
            local = parts.branch
            let exists = (try? await git("rev-parse -q --verify \(Shell.quote("refs/heads/\(parts.branch)"))")) != nil
            if exists {
                let upstream = (try? await git("rev-parse -q --abbrev-ref \(Shell.quote(parts.branch + "@{upstream}"))"))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if upstream == nil || upstream?.isEmpty == true { track = branch.name }
                if upstream == nil || upstream == branch.name { fastForward = branch.name }
            } else {
                try await smartCheckout("checkout -b \(Shell.quote(parts.branch)) --track \(Shell.quote(branch.name))", name: branch.name)
                return
            }
        }
        let current = (try? await git("symbolic-ref -q --short HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if current != local { try await smartCheckout("checkout \(Shell.quote(local))", name: local) }
        if let track { _ = try? await git("branch --set-upstream-to=\(Shell.quote(track)) \(Shell.quote(local))") }
        // Behind only: moved up to the remote's; diverged branches are left for Update to settle.
        if let fastForward, (try? await git("merge-base --is-ancestor HEAD \(Shell.quote(fastForward))")) != nil {
            try await stoppable("merge --ff-only --autostash \(Shell.quote(fastForward))")
        }
    }

    private func smartCheckout(_ command: String, name: String) async throws {
        if (try? await git(command)) != nil { return }
        _ = try await git("stash push --include-untracked -m \(Shell.quote("AI Studio: checkout \(name)"))")
        do {
            _ = try await git(command)
        } catch {
            _ = try? await git("stash pop")
            throw error
        }
        // A stash that doesn't come back cleanly stays in the stash list, with the conflicts to settle.
        _ = try await git("stash pop")
    }

    public func newBranch(_ name: String, from start: String?) async throws {
        _ = try await git("checkout -b \(Shell.quote(name))\(start.map { " " + Shell.quote($0) } ?? "")")
    }

    public func rename(_ branch: String, to name: String) async throws {
        _ = try await git("branch -m \(Shell.quote(branch)) \(Shell.quote(name))")
    }

    /// Rebases the current branch onto `onto`, local changes put aside and back. Stopping on conflicts isn't an
    /// error: `state()` then says what waits.
    public func rebase(onto: String) async throws {
        try await stoppable("rebase --autostash \(Shell.quote(onto))")
    }

    /// Rebases the current branch on the default one as the remote has it now, in one go: every remote fetched,
    /// then the rebase onto the remote's default branch (the local one when no remote has it), local changes put
    /// aside and back. Conflicts stop it as any rebase. Returns what it rebased onto.
    @discardableResult
    public func rebaseOnDefault() async throws -> String {
        try await fetch()
        let base = try await defaultBranch()
        let name = base.hasPrefix("origin/") ? String(base.dropFirst("origin/".count)) : base
        var onto = base
        if onto == name, (try? await git("rev-parse -q --verify \(Shell.quote("refs/remotes/origin/\(name)"))")) != nil {
            onto = "origin/\(name)"
        }
        let branch = (try? await git("symbolic-ref -q --short HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !branch.isEmpty else { throw HostFailure(String(localized: "HEAD is detached: check a branch out to rebase it.")) }
        guard branch != name else { throw HostFailure(String(localized: "This is the default branch itself: Update brings it up to the remote.")) }
        try await rebase(onto: onto)
        return onto
    }

    /// Merges `branch` into the current one, local changes put aside and back.
    public func merge(_ branch: String) async throws {
        try await stoppable("merge --autostash --no-edit \(Shell.quote(branch))")
    }

    /// Pulls the current branch's upstream by rebasing on it (JetBrains' Update Project).
    public func update(rebasing: Bool = true) async throws {
        // A branch that tracks nothing pulls the remote's branch of its name, and tracks it from then on.
        if (try? await git("rev-parse -q --abbrev-ref @{upstream}")) == nil {
            let branch = (try? await git("symbolic-ref -q --short HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !branch.isEmpty else { throw HostFailure(String(localized: "HEAD is detached: check a branch out to update it.")) }
            _ = try? await git("fetch --prune", timeout: .seconds(300))
            let remotes = (try? await git("remote"))?.split(separator: "\n").map(String.init) ?? []
            guard let remote = (remotes.contains("origin") ? ["origin"] + remotes : remotes).first(where: { name in remotes.contains(name) }),
                  (try? await git("rev-parse -q --verify \(Shell.quote("refs/remotes/\(remote)/\(branch)"))")) != nil else {
                throw HostFailure(String(localized: "“\(branch)” isn’t on the remote yet: push it first."))
            }
            _ = try await git("branch --set-upstream-to=\(Shell.quote("\(remote)/\(branch)"))")
        }
        try await stoppable("pull --autostash \(rebasing ? "--rebase" : "--no-rebase --no-edit")", timeout: .seconds(300))
    }

    // MARK: The operation in progress

    public func state() async throws -> GitState {
        let script = [
            "g=$(git rev-parse --git-dir) || exit 1",
            "echo \"branch=$(git symbolic-ref -q --short HEAD)\"",
            "for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do [ -e \"$g/$f\" ] && echo \"op=$f\"; done",
            "[ -f \"$g/rebase-merge/msgnum\" ] && echo \"step=$(cat \"$g/rebase-merge/msgnum\")/$(cat \"$g/rebase-merge/end\")\"",
            "[ -f \"$g/rebase-apply/next\" ] && echo \"step=$(cat \"$g/rebase-apply/next\")/$(cat \"$g/rebase-apply/last\")\"",
            "[ -f \"$g/rebase-merge/head-name\" ] && echo \"rebasing=$(sed 's#^refs/heads/##' \"$g/rebase-merge/head-name\")\"",
            "[ -f \"$g/rebase-merge/onto\" ] && echo \"onto=$(git name-rev --name-only --no-undefined --exclude='tags/*' $(cat \"$g/rebase-merge/onto\") 2>/dev/null || cut -c1-8 \"$g/rebase-merge/onto\")\"",
            "[ -f \"$g/MERGE_HEAD\" ] && echo \"onto=$(git name-rev --name-only --no-undefined $(cat \"$g/MERGE_HEAD\") 2>/dev/null)\"",
            "[ -f \"$g/rebase-merge/stopped-sha\" ] && echo \"stopped=$(git log -1 --format=%s $(cat \"$g/rebase-merge/stopped-sha\") 2>/dev/null)\"",
            "echo '@@'",
            "git diff --name-only -z --diff-filter=U",
        ].joined(separator: "\n")
        return Self.parseState(try await git(raw: GitChanges.readsOnly + script))
    }

    /// The three versions of a conflicted file and the working copy, with Yours and Theirs as JetBrains names
    /// them: in a rebase git's `--theirs` is the user's commit being replayed.
    public func versions(of path: String, during operation: GitOperation?) async -> ConflictVersions {
        // Through a file, read back whole: a command's own output is cut at 100 KB, and a large file's middle went.
        func stage(_ number: Int) async -> String? {
            try? await large("git show :\(number):\(Shell.quote(path)) 2>/dev/null")
        }
        let base = await stage(1), ours = await stage(2), theirs = await stage(3)
        let working = (try? await host.read((root as NSString).appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
        let swapped = operation == .rebase
        return ConflictVersions(base: base, yours: swapped ? theirs : ours, theirs: swapped ? ours : theirs, working: working)
    }

    /// The conflicted file merged again from its three versions with diff3 markers, the base in each block; the
    /// working file is left alone. Nil when a version is missing — added or deleted on one side.
    public func mergedWithBase(_ path: String) async -> String? {
        let quoted = Shell.quote(path)
        let script = """
        d=$(mktemp -d) && git show :1:\(quoted) > "$d/base" 2>/dev/null && git show :2:\(quoted) > "$d/ours" 2>/dev/null \
        && git show :3:\(quoted) > "$d/theirs" 2>/dev/null && { git merge-file -p --diff3 -L ours -L base -L theirs "$d/ours" "$d/base" "$d/theirs"; \
        s=$?; rm -rf "$d"; [ $s -ge 0 ] && [ $s -lt 128 ]; } || { rm -rf "$d"; exit 1; }
        """
        return try? await large(script)
    }

    /// Settles a conflicted file with one side whole; a side that deleted the file deletes it.
    public func accept(_ side: ConflictSide, for paths: [String], during operation: GitOperation?) async throws {
        let gitSide = (side == .yours) != (operation == .rebase) ? "--ours" : "--theirs"
        let stage = gitSide == "--ours" ? 2 : 3
        for path in paths {
            let quoted = Shell.quote(path)
            _ = try await git(raw: "if git cat-file -e :\(stage):\(quoted) 2>/dev/null; then git checkout \(gitSide) -- \(quoted) && git add -- \(quoted); else git rm -q -- \(quoted); fi")
        }
    }

    /// Writes the merged text the user settled on and marks the file resolved.
    public func resolve(_ path: String, with text: String) async throws {
        try await host.write(Data(text.utf8), to: (root as NSString).appendingPathComponent(path))
        try await markResolved([path])
    }

    /// Marks files settled by hand — edited in the editor — refusing one that still has conflict markers: git would
    /// take it as it is, markers and all.
    public func markSettled(_ paths: [String]) async throws {
        for path in paths {
            let text = (try? await host.read((root as NSString).appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
            if let text, ConflictText(text) != nil {
                throw HostFailure(String(localized: "\(path) still has conflict markers (<<<<<<<): settle them first, or take one side."))
            }
        }
        try await markResolved(paths)
    }

    public func markResolved(_ paths: [String]) async throws {
        _ = try await git("add -- \(paths.map(Shell.quote).joined(separator: " "))")
    }

    /// Goes on with the operation once its conflicts are settled, keeping the messages git proposes.
    /// A cherry-pick, revert or rebase step whose commit would now change nothing — Yours taken for every
    /// file — is left out, as git's own advice says: git refused to go on and the operation just waited.
    public func continueOperation(_ operation: GitOperation) async throws {
        if operation.canSkip, (try? await git("diff --cached --quiet HEAD")) != nil {
            try await skip(operation)
            return
        }
        let result = try await host.run("GIT_EDITOR=true git -c core.editor=true \(operation.command) --continue", in: root, timeout: .seconds(120))
        guard result.status != 0 else { return }
        // Stopped again on the next commit's conflicts: that is for the user to settle, not a failure.
        let after = try? await state()
        if let after, after.operation != nil, !after.conflicts.isEmpty { return }
        if after?.operation == nil { return }
        throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func skip(_ operation: GitOperation) async throws {
        guard operation.canSkip else { return }
        try await stoppable("\(operation.command) --skip")
    }

    /// Files in conflict that no merge or rebase waits on — left by a stash applied over changes — put back as the
    /// last commit has them; one the last commit hasn't is removed.
    public func discardConflicts(_ paths: [String]) async throws {
        for path in paths {
            let quoted = Shell.quote(path)
            _ = try await git(raw: "if git cat-file -e HEAD:\(quoted) 2>/dev/null; then git reset -q -- \(quoted) && git checkout HEAD -- \(quoted); else git rm -qf -- \(quoted); fi")
        }
    }

    public func abort(_ operation: GitOperation) async throws {
        _ = try await git("\(operation.command) --abort")
    }

    // MARK: Interactive rebase

    /// The current branch's commits not in `base`, oldest first, for an interactive rebase.
    public func commits(since base: String, limit: Int = 200) async throws -> [GitCommit] {
        let output = try await git("log --reverse --max-count=\(limit) --format='%H%x00%an%x00%ct%x00%s' \(Shell.quote(base))..HEAD")
        return Self.parseCommits(output)
    }

    /// Runs an interactive rebase of the commits after `base` with the plan given: git's editor for the plan is
    /// replaced by the plan written beforehand, rewording by amending the message, squashes keep both messages.
    public func rebaseInteractively(onto base: String, plan: [RebaseStep]) async throws {
        let folder = try await git(raw: "mktemp -d").trimmingCharacters(in: .whitespacesAndNewlines)
        var messages: [String: String] = [:]
        for step in plan where step.action == .reword {
            let file = "\(folder)/\(step.commit.hash).msg"
            try await host.write(Data((step.message ?? step.commit.subject).utf8), to: file)
            messages[step.commit.hash] = file
        }
        let todo = folder + "/todo"
        try await host.write(Data(Self.todo(plan, messages: messages).utf8), to: todo)
        // The folder stays in the host's temporary folder: a rebase that stops on a conflict still needs the
        // messages of the commits after it.
        try await stoppable("-c core.editor=true rebase -i --autostash \(Shell.quote(base))", environment: "GIT_SEQUENCE_EDITOR=\(Shell.quote("cp " + Shell.quote(todo)))")
    }

    /// The plan as git's todo list: `reword` becomes a pick and an amend with the new message, so no editor opens.
    static func todo(_ plan: [RebaseStep], messages: [String: String]) -> String {
        var lines: [String] = []
        for step in plan {
            let subject = step.commit.subject.replacingOccurrences(of: "\n", with: " ")
            switch step.action {
            case .reword:
                lines.append("pick \(step.commit.hash) \(subject)")
                if let file = messages[step.commit.hash] { lines.append("exec git commit --amend --allow-empty -q -F \(Shell.quote(file))") }
            default:
                lines.append("\(step.action.rawValue) \(step.commit.hash) \(subject)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Running git

    /// Runs a git command that may stop for the user (conflicts): a stop leaves the repository in an operation,
    /// which isn't an error; anything else that fails is.
    func stoppable(_ arguments: String, environment: String = "", timeout: Duration = .seconds(120)) async throws {
        let result = try await host.run("\(environment.isEmpty ? "" : environment + " ")GIT_EDITOR=true git \(arguments)", in: root, timeout: timeout)
        guard result.status != 0 else { return }
        if let state = try? await state(), state.operation != nil { return }
        throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    func git(_ arguments: String, timeout: Duration = .seconds(60)) async throws -> String {
        try await git(raw: "GIT_EDITOR=true GIT_TERMINAL_PROMPT=0 git \(arguments)", timeout: timeout)
    }

    @discardableResult
    func git(raw command: String, timeout: Duration = .seconds(60)) async throws -> String {
        let result = try await host.run(command, in: root, timeout: timeout)
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output
    }

    /// Runs a shell command whose output may be large — a long log, a big diff, a blame — with its standard output
    /// into a file on the host, read back whole: what the host returns of a command is cut to keep agents'
    /// context small. `allowing` are the exit statuses that aren't failures.
    func large(_ command: String, allowing: Set<Int32> = [0], timeout: Duration = .seconds(120)) async throws -> String {
        let file = try await git(raw: "mktemp").trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try await host.run("( \(command) ) > \(Shell.quote(file))", in: root, timeout: timeout)
        defer { Task { [host, root] in _ = try? await host.run("rm -f \(Shell.quote(file))", in: root, timeout: .seconds(30)) } }
        guard allowing.contains(result.status) else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return String(decoding: try await host.read(file), as: UTF8.self)
    }

    /// `git` with large output, as `large` runs it.
    func gitLarge(_ arguments: String, timeout: Duration = .seconds(120)) async throws -> String {
        try await large("GIT_EDITOR=true GIT_TERMINAL_PROMPT=0 git \(arguments)", timeout: timeout)
    }

    // MARK: Parsing

    static func lines(_ output: String) -> [String] {
        output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// `for-each-ref` with `branchFormat`: a branch a line, its fields split by NUL; the remotes' `HEAD` left out.
    static func parseBranches(_ output: String) -> [GitBranch] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 8 else { return nil }
            let ref = fields[0]
            let isRemote = ref.hasPrefix("refs/remotes/")
            let name = String(ref.dropFirst(isRemote ? "refs/remotes/".count : "refs/heads/".count))
            guard !(isRemote && name.hasSuffix("/HEAD")) else { return nil }
            let track = fields[3]
            func count(_ word: String) -> Int {
                guard let range = track.range(of: word + " ") else { return 0 }
                return Int(track[range.upperBound...].prefix { $0.isNumber }) ?? 0
            }
            return GitBranch(
                name: name, isRemote: isRemote, isCurrent: fields[1] == "*", upstream: fields[2].isEmpty ? nil : fields[2],
                ahead: count("ahead"), behind: count("behind"), upstreamGone: track == "gone",
                commit: fields[4], subject: fields[7...].joined(separator: " "),
                date: Date(timeIntervalSince1970: TimeInterval(fields[5]) ?? 0),
                // The current branch's worktree is this one.
                worktree: fields[1] == "*" || fields[6].isEmpty ? nil : fields[6]
            )
        }
    }

    static func parseState(_ output: String) -> GitState {
        let parts = output.components(separatedBy: "@@\n")
        var state = GitState()
        for line in parts[0].split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals], value = String(line[line.index(after: equals)...])
            switch key {
            case "branch": state.branch = value.isEmpty ? nil : value
            case "op":
                state.operation = switch value {
                case "rebase-merge", "rebase-apply": .rebase
                case "MERGE_HEAD": .merge
                case "CHERRY_PICK_HEAD": .cherryPick
                case "REVERT_HEAD": .revert
                default: state.operation
                }
            case "step":
                let numbers = value.split(separator: "/").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if numbers.count == 2 { state.step = (numbers[0], numbers[1]) }
            case "rebasing": if state.branch == nil { state.branch = value }
            case "onto": if !value.isEmpty { state.incoming = value }
            case "stopped": if !value.isEmpty { state.stoppedSubject = value }
            default: break
            }
        }
        if parts.count > 1 {
            state.conflicts = parts[1].split(separator: "\0").map(String.init).filter { !$0.isEmpty && $0 != "\n" }
        }
        return state
    }

    static func parseCommits(_ output: String) -> [GitCommit] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4 else { return nil }
            return GitCommit(hash: fields[0], subject: fields[3...].joined(separator: " "), author: fields[1],
                             date: Date(timeIntervalSince1970: TimeInterval(fields[2]) ?? 0))
        }
    }
}
