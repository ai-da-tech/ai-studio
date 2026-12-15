import BuiltinTools
import Foundation

/// A task's own working copy of a repository, so tasks of one project run side by side: a git worktree on the
/// task's branch, made where the project is — this Mac, an SSH host, a sandbox — inside the repository's git
/// folder (`.git/ai-studio-worktrees/<id>`), out of the project's files and of every file search. It starts from
/// the repository's HEAD: changes not committed in the main working copy aren't in it.
public enum TaskWorktrees {
    /// The worktree's folder for a task: the start of its id.
    public static func name(of taskID: UUID) -> String {
        String(taskID.uuidString.prefix(8)).lowercased()
    }

    /// The task's worktree of the repository in `folder`, made on `branch` — taken up again if the branch is there
    /// already, from HEAD otherwise; the same folder again if it was made before. Returns its path.
    public static func make(of folder: String, task taskID: UUID, branch: String, on host: any ProjectHost) async throws -> String {
        let quoted = Shell.quote(branch)
        let script = [
            "set -e",
            "git rev-parse --verify --quiet HEAD >/dev/null || { echo 'The repository has no commit yet to start a working copy from.' >&2; exit 3; }",
            "git check-ref-format --branch \(quoted) >/dev/null",
            #"common="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)""#,
            #"dir="$common/ai-studio-worktrees/"# + name(of: taskID) + #"""#,
            #"if [ -e "$dir/.git" ]; then echo "$dir"; exit 0; fi"#,
            #"mkdir -p "$common/ai-studio-worktrees""#,
            "if git show-ref --verify --quiet \(Shell.quote("refs/heads/" + branch)); then git worktree add -q \"$dir\" \(quoted) >&2; "
                + "else git worktree add -q -b \(quoted) \"$dir\" HEAD >&2; fi",
            #"echo "$dir""#,
        ].joined(separator: "\n")
        let result = try await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(300))
        let lines = result.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard result.status == 0, let path = lines.last, path.hasPrefix("/") else {
            let message = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HostFailure(message.isEmpty ? String(localized: "The task’s own working copy couldn’t be made.") : message)
        }
        return path
    }

    /// Whether the worktree has changes not committed — kept rather than removed.
    public static func hasChanges(_ worktree: String, on host: any ProjectHost) async -> Bool {
        guard let result = try? await host.run(GitChanges.readsOnly + "git status --porcelain", in: worktree, timeout: .seconds(60)), result.status == 0 else { return true }
        return !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Removes the worktree when nothing in it is left uncommitted, and its branch when that has nothing of its own
    /// (no commit the repository's HEAD hasn't got). True when it was removed; false keeps it, work and all.
    @discardableResult
    public static func remove(_ worktree: String, of folder: String, branch: String, on host: any ProjectHost) async -> Bool {
        guard await !hasChanges(worktree, on: host) else { return false }
        guard let result = try? await host.run("git worktree remove " + Shell.quote(worktree), in: folder, timeout: .seconds(120)),
              result.status == 0 else { return false }
        _ = try? await host.run("git worktree prune; git branch -d " + Shell.quote(branch) + " >/dev/null 2>&1; true", in: folder, timeout: .seconds(60))
        return true
    }
}
