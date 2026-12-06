import Foundation

/// A repository at a glance, for lists of a project's repositories: its branch and how far it is from its
/// upstream.
public struct GitSummary: Sendable, Equatable {
    /// Nil when HEAD is detached.
    public var branch: String?
    public var ahead = 0
    public var behind = 0
    public var hasUpstream = false

    public init(branch: String? = nil, ahead: Int = 0, behind: Int = 0, hasUpstream: Bool = false) {
        self.branch = branch
        self.ahead = ahead
        self.behind = behind
        self.hasUpstream = hasUpstream
    }
}

extension GitRepository {
    /// The branch and ahead/behind, read in one quick call (changed files left out).
    public func summary() async throws -> GitSummary {
        Self.parseSummary(try await git("status --porcelain=v2 --branch --untracked-files=no --ignore-submodules=all"))
    }

    /// `--porcelain=v2 --branch` headers: `# branch.head main`, `# branch.upstream origin/main`, `# branch.ab +1 -2`.
    static func parseSummary(_ output: String) -> GitSummary {
        var summary = GitSummary()
        for line in output.split(separator: "\n") where line.hasPrefix("# branch.") {
            let fields = line.split(separator: " ")
            guard fields.count >= 3 else { continue }
            switch fields[1] {
            case "branch.head": summary.branch = fields[2] == "(detached)" ? nil : String(fields[2])
            case "branch.upstream": summary.hasUpstream = true
            case "branch.ab" where fields.count >= 4:
                summary.ahead = Int(fields[2].dropFirst()) ?? 0
                summary.behind = Int(fields[3].dropFirst()) ?? 0
            default: break
            }
        }
        return summary
    }
}

/// What switching a repository to a branch by name did.
public enum BranchSwitch: Sendable, Equatable {
    /// It was on that branch already.
    case alreadyOn
    /// Switched to its local branch, or to a new one tracking the remote's.
    case switched
    /// Made from where it was, and switched to.
    case created
    /// Neither it nor its remotes have the branch, and it wasn't to be made.
    case missing
}

extension GitRepository {
    /// Local branch names and remote ones (`origin/x`), for finding a branch by name across repositories.
    public func branchNames() async throws -> (local: Set<String>, remote: Set<String>) {
        let lines = Self.lines(try await git("for-each-ref --format='%(refname)' refs/heads refs/remotes"))
        var local = Set<String>(), remote = Set<String>()
        for line in lines {
            if line.hasPrefix("refs/heads/") {
                local.insert(String(line.dropFirst("refs/heads/".count)))
            } else if line.hasPrefix("refs/remotes/"), !line.hasSuffix("/HEAD") {
                remote.insert(String(line.dropFirst("refs/remotes/".count)))
            }
        }
        return (local, remote)
    }

    /// Switches to the branch `name`: its local branch, else a remote's (tracked), else — when `creating` — one
    /// made where the repository is. Local changes are put aside and back, as Checkout does.
    public func switchBranch(named name: String, creating: Bool) async throws -> BranchSwitch {
        if (try? await git("symbolic-ref -q --short HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) == name { return .alreadyOn }
        let names = try await branchNames()
        func branch(_ name: String, remote: Bool) -> GitBranch {
            GitBranch(name: name, isRemote: remote, isCurrent: false, upstream: nil, ahead: 0, behind: 0, upstreamGone: false,
                      commit: "", subject: "", date: .distantPast)
        }
        if names.local.contains(name) {
            try await checkout(branch(name, remote: false))
            return .switched
        }
        if let remote = names.remote.sorted(by: { ($0.hasPrefix("origin/") ? 0 : 1, $0) < ($1.hasPrefix("origin/") ? 0 : 1, $1) })
            .first(where: { $0.split(separator: "/", maxSplits: 1).last.map(String.init) == name }) {
            try await checkout(branch(remote, remote: true))
            return .switched
        }
        guard creating else { return .missing }
        try await newBranch(name, from: nil)
        return .created
    }
}
