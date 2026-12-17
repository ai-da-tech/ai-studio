import Foundation

/// A task's accepted changes, sent out: a branch of their own, one commit of what is in the index, a push.
/// The pull request is opened on GitHub afterwards, by whoever holds the token.
public enum GitPublish {
    /// What the user confirmed in the Commit & Pull Request window.
    public struct Plan: Sendable, Equatable {
        public var branch: String
        public var message: String
        public init(branch: String, message: String) {
            self.branch = branch
            self.message = message
        }
    }

    /// Where the repository stands before publishing: its branch, its GitHub repository, what is accepted.
    public struct State: Sendable, Equatable {
        /// The branch checked out now, which the pull request goes into; nil when HEAD is detached.
        public var branch: String?
        /// `owner/repo` of `origin`, when it is on GitHub.
        public var gitHubRepository: String?
        /// `origin` elsewhere, read as a GitLab project: its server and path; GitLab answers whether it is one.
        public var gitLabProject: GitLabProject?
        /// Paths in the index, as they will be committed.
        public var staged: [String]
        public var revision: String
        public var destination: String
        public var indexFingerprint: String
    }

    /// A project on a GitLab server, gitlab.com or a company's own: `https://gitlab.acme.com` and `group/sub/app`.
    public struct GitLabProject: Sendable, Equatable {
        public var server: URL
        public var path: String
        public init(server: URL, path: String) {
            self.server = server
            self.path = path
        }
        /// The server's host, which its token is kept under.
        public var host: String { server.host() ?? server.absoluteString }
    }

    /// The GitLab project of a remote that isn't on GitHub: `git@host:group/app.git`, `ssh://git@host:2222/group/app.git`
    /// or `https://host/group/sub/app.git`. Merge requests go to the server over HTTPS.
    public static func gitLabProject(fromRemote url: String) -> GitLabProject? {
        let remote = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty, gitHubRepository(fromRemote: remote) == nil else { return nil }
        var host: String
        var path: String
        if let components = URLComponents(string: remote), let found = components.host, components.scheme != nil {
            host = found
            path = components.path
        } else if let at = remote.firstIndex(of: "@"), let colon = remote[at...].firstIndex(of: ":") {
            // scp-like: git@host:group/app.git
            host = String(remote[remote.index(after: at)..<colon])
            path = String(remote[remote.index(after: colon)...])
        } else {
            return nil
        }
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        guard path.split(separator: "/").count >= 2, !host.isEmpty, let server = URL(string: "https://\(host)") else { return nil }
        return GitLabProject(server: server, path: path)
    }

    /// `ai/1a2b3c4d-fix-the-cancel-button`: the task's id keeps it unique, the title makes it readable.
    public static func branchName(taskID: UUID, title: String) -> String {
        let id = taskID.uuidString.prefix(8).lowercased()
        var slug = ""
        for character in title.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                slug.append(character)
            } else if !slug.isEmpty, slug.last != "-" {
                slug.append("-")
            }
        }
        slug = String(slug.prefix(40))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "ai/\(id)" : "ai/\(id)-\(slug)"
    }

    /// The title as the subject line and the summary under it, wrapped at nothing: git and GitHub wrap it.
    public static func commitMessage(title: String, summary: String) -> String {
        let subject = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? subject : "\(subject)\n\n\(body)"
    }

    /// `owner/repo` from a GitHub remote URL in any of its forms; nil for other hosts.
    public static func gitHubRepository(fromRemote url: String) -> String? {
        var rest = url.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["git@github.com:", "ssh://git@github.com/", "https://github.com/", "http://github.com/", "git://github.com/"] where rest.hasPrefix(prefix) {
            rest.removeFirst(prefix.count)
            while rest.hasSuffix("/") { rest.removeLast() }
            if rest.hasSuffix(".git") { rest.removeLast(4) }
            let parts = rest.split(separator: "/")
            return parts.count == 2 ? "\(parts[0])/\(parts[1])" : nil
        }
        // `https://user:token@github.com/owner/repo`.
        if let components = URLComponents(string: rest), components.host == "github.com" {
            var path = components.path
            while path.hasSuffix("/") { path.removeLast() }
            if path.hasSuffix(".git") { path.removeLast(4) }
            let parts = path.split(separator: "/")
            return parts.count == 2 ? "\(parts[0])/\(parts[1])" : nil
        }
        return nil
    }

    public static func state(of repository: String, on host: any ProjectHost) async throws -> State {
        let branch = try await output("git symbolic-ref --quiet --short HEAD || true", in: repository, on: host)
        let remote = try await output("git remote get-url origin 2>/dev/null || true", in: repository, on: host)
        let staged = try await output("git diff --cached --name-only", in: repository, on: host)
        return State(
            branch: branch.isEmpty ? nil : branch,
            gitHubRepository: gitHubRepository(fromRemote: remote),
            gitLabProject: gitLabProject(fromRemote: remote),
            staged: staged.split(separator: "\n").map(String.init),
            revision: try await output("git rev-parse --verify HEAD 2>/dev/null || true", in: repository, on: host),
            destination: try await output("git remote get-url --push --all origin 2>/dev/null | git hash-object --stdin", in: repository, on: host),
            indexFingerprint: try await output("git ls-files --stage -z | git hash-object --stdin", in: repository, on: host)
        )
    }

    /// Recheck a saved publication without requiring the original staged files after a commit.
    public static func canResume(_ current: State, preview: State, branch: String, commit: String?) -> Bool {
        guard let commit else { return current == preview }
        return current.branch == branch && current.revision == commit && current.destination == preview.destination
            && current.gitHubRepository == preview.gitHubRepository && current.gitLabProject == preview.gitLabProject
    }

    /// One step done, for the progress shown while publishing.
    public enum Step: Sendable, Equatable {
        case branched, committed, pushed
    }

    /// Makes the branch from where the repository is (staying on it), commits the index to it and pushes it to
    /// `origin`. The working copy keeps whatever wasn't accepted. Returns the commit.
    @discardableResult
    public static func commitAndPush(_ plan: Plan, in repository: String, on host: any ProjectHost, progress: @Sendable (Step) async -> Void = { _ in }) async throws -> String {
        let commit = try await self.commit(plan, in: repository, on: host, progress: progress)
        try await push(plan.branch, in: repository, on: host)
        await progress(.pushed)
        return commit
    }

    /// Makes the branch from where the repository is (staying on it) and commits the index to it.
    @discardableResult
    public static func commit(_ plan: Plan, in repository: String, on host: any ProjectHost, progress: @Sendable (Step) async -> Void = { _ in }) async throws -> String {
        let branch = Shell.quote(plan.branch)
        guard try await host.run("git check-ref-format --branch \(branch)", in: repository, timeout: .seconds(20)).status == 0 else {
            throw HostFailure(String(localized: "“\(plan.branch)” can’t be a branch name."))
        }
        guard try await host.run("git diff --cached --quiet", in: repository, timeout: .seconds(60)).status != 0 else {
            throw HostFailure(String(localized: "Nothing is accepted: accept the changes to send in Changes first."))
        }
        // An existing branch of the same task is taken up again rather than refused.
        try await run("git switch \(branch) 2>/dev/null || git switch -c \(branch)", in: repository, on: host)
        await progress(.branched)
        // The message goes through a file, so no quoting can break it; `.git` is a file in a worktree.
        let file = try await output("git rev-parse --git-path AI_STUDIO_COMMIT_MESSAGE", in: repository, on: host)
        let path = file.hasPrefix("/") ? file : (repository as NSString).appendingPathComponent(file)
        try await host.write(Data(plan.message.utf8), to: path)
        try await run("git commit -q -F \(Shell.quote(path)); code=$?; rm -f \(Shell.quote(path)); exit $code", in: repository, on: host)
        await progress(.committed)
        return try await output("git rev-parse HEAD", in: repository, on: host)
    }

    /// Accepts every change in the working copy — new files too — as a task's own worktree has only its work.
    public static func acceptAll(in repository: String, on host: any ProjectHost) async throws {
        try await run("git add -A", in: repository, on: host)
    }

    /// Pushes the branch to `origin`, tracking it.
    public static func push(_ branch: String, in repository: String, on host: any ProjectHost) async throws {
        try await run("git push -u origin \(Shell.quote(branch))", in: repository, on: host, timeout: .seconds(180))
    }

    /// Brings a branch committed in a sandbox's private clone into the repository on this Mac, through the
    /// `sandbox-<name>` remote sbx keeps there; the Mac's working copy and checked-out branch are untouched.
    public static func fetch(_ branch: String, fromRemote remote: String, in repository: String, on host: any ProjectHost) async throws {
        let ref = Shell.quote("+refs/heads/\(branch):refs/heads/\(branch)")
        try await run("git fetch -q \(Shell.quote(remote)) \(ref)", in: repository, on: host, timeout: .seconds(180))
    }

    private static func output(_ command: String, in repository: String, on host: any ProjectHost) async throws -> String {
        let result = try await host.run(command, in: repository, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func run(_ command: String, in repository: String, on host: any ProjectHost, timeout: Duration = .seconds(60)) async throws {
        let result = try await host.run(command, in: repository, timeout: timeout)
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}
