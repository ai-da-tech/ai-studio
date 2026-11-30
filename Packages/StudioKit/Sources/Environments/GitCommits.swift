import Foundation

/// A branch's commits on the project's host, for automations that react to new ones.
public enum GitCommits {
    /// The branch's latest commit and the branch's name (the current one when `branch` is empty).
    public static func head(of branch: String, in repository: String, on host: any ProjectHost) async throws -> (commit: String, branch: String) {
        let ref = branch.isEmpty ? "HEAD" : Shell.quote(branch)
        let result = try await host.run("git rev-parse \(ref) && git rev-parse --abbrev-ref \(ref)", in: repository, timeout: .seconds(60))
        let lines = result.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard result.status == 0, lines.count >= 2, lines[0].count >= 7 else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (lines[0], lines[1])
    }

    /// The commits after `old` up to `new`, newest first, as `git log --oneline` gives them — at most `limit`.
    /// Empty when `old` isn't an ancestor any more, as after a force push; then `new` alone is shown.
    public static func between(_ old: String, and new: String, in repository: String, on host: any ProjectHost, limit: Int = 50) async throws -> [String] {
        let range = "\(Shell.quote(old))..\(Shell.quote(new))"
        let command = "git merge-base --is-ancestor \(Shell.quote(old)) \(Shell.quote(new)) && git log --oneline --no-decorate -n \(limit) \(range) || git log --oneline --no-decorate -n 1 \(Shell.quote(new))"
        let result = try await host.run(command, in: repository, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }
}
