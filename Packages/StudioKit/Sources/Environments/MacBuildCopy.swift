import Foundation
import Store

/// A copy on this Mac of a task's working copy in a sandbox or a container, for what only a Mac builds — Xcode,
/// Swift packages that need AppKit, simulators. The working copy as it is, uncommitted changes and new files
/// included (what .gitignore leaves out stays out), is taken as a commit made with a separate index — the
/// sandbox's index, HEAD and branches are untouched — brought here as a git bundle of only what this Mac's
/// repository lacks, and checked out in a worktree of that repository (`.git/ai-studio-worktrees/build-<task>`),
/// out of the user's working copy. Called again, it takes the copy up again: ignored files such as `.build` stay,
/// so builds stay incremental. The same contents give the same commit, so an unchanged copy brings nothing.
public enum MacBuildCopy {
    /// The copy's name for a task: `build-` and the start of its identifier.
    public static func name(of task: String) -> String {
        "build-" + String(task.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(8))
    }

    /// Where the snapshot of the task's working copy is kept, in the sandbox and here.
    static func reference(_ name: String) -> String { "refs/ai-studio/builds/\(name)" }

    /// Brings the working copy at `folder` on `host` into the task's copy of `repository` on this Mac; returns the
    /// copy's path.
    public static func sync(_ folder: String, on host: any ProjectHost, into repository: String, task: String,
                            here: any ProjectHost = LocalHost()) async throws -> String {
        let name = name(of: task)
        let ref = reference(name)
        // What this Mac has: its branches, remote branches and earlier snapshots. A repository with no history of
        // its own (an SSH project's, made here) gets the working copy alone, without the commits under it.
        let known = try await here.run("git for-each-ref --format='%(objectname) %(refname)' refs/heads refs/remotes refs/ai-studio | head -500",
                                       in: repository, timeout: .seconds(60), limit: 100_000)
        let refs = known.output.split(whereSeparator: \.isNewline).compactMap { line -> (commit: String, ref: String)? in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            return parts.count == 2 && isCommitName(parts[0]) ? (parts[0], parts[1]) : nil
        }
        let hasHistory = refs.contains { !$0.ref.hasPrefix("refs/ai-studio/") }
        let commit = try await snapshot(folder, on: host, ref: ref, withHistory: hasHistory)
        let present = try await here.run("git cat-file -e \(commit)^{commit}", in: repository, timeout: .seconds(60))
        if present.status != 0 {
            let commits = Array(Set(refs.map(\.commit))).sorted()
            try await bring(ref, from: folder, on: host, into: repository, excluding: commits, here: here)
        } else {
            _ = try? await here.run("git update-ref \(Shell.quote(ref)) \(commit)", in: repository, timeout: .seconds(60))
        }
        return try await checkOut(commit, name: name, in: repository, on: here)
    }

    /// The copy on this Mac of the repository at `folder` where `project` is, brought up to date: for a sandbox
    /// or a container, in the repository at the same path here (a folder without git is shared with it, so it is
    /// itself); for an SSH host, in AI Studio's own repository for it. Nil for a project on this Mac.
    /// `repository` is the project's repository `folder` belongs to — itself, or the one a task's own worktree
    /// there was made from.
    public static func copy(of folder: String, repository: String? = nil, for project: Project, task: String) async throws -> String? {
        let host = ProjectHosts.host(for: project)
        let repository = repository ?? folder
        switch project.environment {
        case .local:
            return nil
        case .sandbox, .container:
            // sbx and containers keep each repository at the path it has here.
            guard FileManager.default.fileExists(atPath: (repository as NSString).appendingPathComponent(".git")) else { return folder }
            return try await sync(folder, on: host, into: repository, task: task)
        case .ssh:
            return try await sync(folder, on: host, into: try await home(for: project, repository: repository), task: task)
        }
    }

    /// Where `copy(of:for:task:)` keeps them, to remove a task's: the repositories here, existing ones only.
    public static func homes(for project: Project) -> [String] {
        let folders: [String] = switch project.environment {
        case .local: []
        case .sandbox, .container: ProjectHosts.folders(of: project)
        case .ssh: ProjectHosts.folders(of: project).map { homeFolder(for: project, repository: $0).path(percentEncoded: false) }
        }
        return folders.filter { FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent(".git")) }
    }

    static func homeFolder(for project: Project, repository: String) -> URL {
        URL.applicationSupportDirectory.appending(
            path: "AI Studio/BuildCopies/\(ProjectSandbox.name(projectName: project.name, id: project.id))/\((repository as NSString).lastPathComponent)",
            directoryHint: .isDirectory)
    }

    /// The repository on this Mac that copies of a repository on an SSH host go into: AI Studio's own, made the
    /// first time.
    static func home(for project: Project, repository: String, here: any ProjectHost = LocalHost()) async throws -> String {
        let folder = homeFolder(for: project, repository: repository)
        let path = folder.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: folder.appending(path: ".git").path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let made = try await here.run("git init -q", in: path, timeout: .seconds(60))
            guard made.status == 0 else { throw HostFailure(made.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        return path
    }

    /// Removes the task's copy and its snapshot here, whatever is in it: it is only ever a copy.
    public static func remove(task: String, from repository: String, on here: any ProjectHost = LocalHost()) async {
        let name = name(of: task)
        let script = [
            #"common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)" || exit 0"#,
            #"dir="$common/ai-studio-worktrees/"# + name + #"""#,
            #"[ -e "$dir" ] && git worktree remove --force "$dir""#,
            "git worktree prune",
            "git update-ref -d \(Shell.quote(reference(name))) 2>/dev/null",
            "true",
        ].joined(separator: "\n")
        _ = try? await here.run("sh -c " + Shell.quote(script), in: repository, timeout: .seconds(120))
    }

    /// The working copy at `folder` as a commit — on HEAD `withHistory`, alone otherwise — its date fixed so the
    /// same contents give the same commit; kept under `ref` so the bundle can name it.
    static func snapshot(_ folder: String, on host: any ProjectHost, ref: String, withHistory: Bool) async throws -> String {
        let script = [
            "set -e",
            "git rev-parse --git-dir >/dev/null",
            #"index="$(mktemp)""#,
            #"trap 'rm -f "$index"' EXIT"#,
            // From the real index, whose file times spare hashing the unchanged files again; its own time kept, by
            // which git tells files changed in the same second as the index was written (racy git).
            #"cp -p "$(git rev-parse --git-path index)" "$index" 2>/dev/null || rm -f "$index""#,
            #"GIT_INDEX_FILE="$index" git add -A"#,
            #"tree="$(GIT_INDEX_FILE="$index" git write-tree)""#,
            withHistory ? #"parent="$(git rev-parse -q --verify HEAD^{commit} || true)""# : "parent=''",
            "export GIT_AUTHOR_NAME='AI Studio' GIT_AUTHOR_EMAIL=ai-studio@localhost GIT_COMMITTER_NAME='AI Studio' GIT_COMMITTER_EMAIL=ai-studio@localhost",
            "export GIT_AUTHOR_DATE='1970-01-01T00:00:00Z' GIT_COMMITTER_DATE='1970-01-01T00:00:00Z'",
            #"commit="$(git commit-tree "$tree" ${parent:+-p "$parent"} -m 'AI Studio: the working copy, to build on the Mac')""#,
            "git update-ref \(Shell.quote(ref)) \"$commit\"",
            #"echo "$commit""#,
        ].joined(separator: "\n")
        let result = try await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(600))
        guard result.status == 0, let commit = lastLine(result.output), isCommitName(commit) else {
            throw HostFailure(String(localized: "The working copy couldn’t be taken to build on this Mac: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))"))
        }
        return commit
    }

    /// Bundles `ref` without what the `excluding` commits this Mac has already hold (those the other side has
    /// too), reads it here and fetches it.
    static func bring(_ ref: String, from folder: String, on host: any ProjectHost, into repository: String,
                      excluding commits: [String], here: any ProjectHost) async throws {
        let inside = "/tmp/ai-studio-\(UUID().uuidString.prefix(8).lowercased()).bundle"
        let script = [
            "set -e",
            "not=''",
            "for c in \(commits.joined(separator: " ")); do git cat-file -e \"$c^{commit}\" 2>/dev/null && not=\"$not ^$c\"; done",
            "git bundle create -q \(Shell.quote(inside)) \(Shell.quote(ref)) $not",
        ].joined(separator: "\n")
        let made = try await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(600))
        defer { Task { _ = try? await host.run("rm -f \(Shell.quote(inside))", in: "/", timeout: .seconds(30)) } }
        guard made.status == 0 else {
            throw HostFailure(String(localized: "The working copy couldn’t be bundled to build on this Mac: \(made.output.trimmingCharacters(in: .whitespacesAndNewlines))"))
        }
        let local = FileManager.default.temporaryDirectory.appending(path: (inside as NSString).lastPathComponent)
        if here is LocalHost { try await host.download(inside, to: local) } else { try await here.write(try await host.read(inside), to: local.path(percentEncoded: false)) }
        defer { try? FileManager.default.removeItem(at: local) }
        let fetched = try await here.run("git fetch -q \(Shell.quote(local.path(percentEncoded: false))) \(Shell.quote("+\(ref):\(ref)"))",
                                         in: repository, timeout: .seconds(600))
        guard fetched.status == 0 else {
            throw HostFailure(String(localized: "The working copy couldn’t be brought to this Mac: \(fetched.output.trimmingCharacters(in: .whitespacesAndNewlines))"))
        }
    }

    /// The task's worktree of `repository`, made or taken up again at `commit`: tracked files as in the commit,
    /// files it no longer has removed, ignored ones (build products) kept.
    static func checkOut(_ commit: String, name: String, in repository: String, on here: any ProjectHost) async throws -> String {
        let script = [
            "set -e",
            #"common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)""#,
            #"dir="$common/ai-studio-worktrees/"# + name + #"""#,
            #"if [ -e "$dir/.git" ]; then"#,
            #"  git -C "$dir" checkout -q --detach -f "# + commit + " >&2",
            #"  git -C "$dir" clean -q -fd >&2"#,
            "else",
            #"  mkdir -p "$common/ai-studio-worktrees""#,
            #"  git worktree add -q --detach "$dir" "# + commit + " >&2",
            "fi",
            #"echo "$dir""#,
        ].joined(separator: "\n")
        let result = try await here.run("sh -c " + Shell.quote(script), in: repository, timeout: .seconds(600))
        guard result.status == 0, let path = lastLine(result.output), path.hasPrefix("/") else {
            throw HostFailure(String(localized: "The copy to build on this Mac couldn’t be checked out: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))"))
        }
        return logical(path)
    }

    /// `/private/var/…` as `/var/…`, the path Xcode's tools write into debug information, when both are the same
    /// folder: the debugger then finds the copy's files by the path it is given.
    static func logical(_ path: String) -> String {
        guard path.hasPrefix("/private/") else { return path }
        let short = String(path.dropFirst("/private".count))
        guard let a = realpath(short, nil), let b = realpath(path, nil) else { return path }
        defer { free(a); free(b) }
        return String(cString: a) == String(cString: b) ? short : path
    }

    static func lastLine(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
    }

    static func isCommitName(_ text: String) -> Bool {
        (text.count == 40 || text.count == 64) && text.allSatisfy(\.isHexDigit)
    }
}
