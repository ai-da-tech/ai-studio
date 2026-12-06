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
