import BuiltinTools
import Foundation

/// Files as they were before an agent's turn, to bring back: the repository's working copy — changed, new and
/// untracked files, not ignored ones — written as a git tree through an index of its own, so the user's index,
/// branches and stashes stay as they are. Restoring puts the files back and removes those made since.
public enum Checkpoints {
    /// An index of its own, seeded from the repository's so unchanged files aren't read again; `body` runs with it.
    static func withOwnIndex(_ body: String) -> String {
        #"index="$(mktemp)" && cp "$(git rev-parse --git-path index)" "$index" 2>/dev/null; export GIT_INDEX_FILE="$index"; "#
            + "{ " + body + #"; }; status=$?; rm -f "$index"; exit $status"#
    }

    /// The tree of the working copy as it is now; nil when `folder` isn't a git repository's.
    public static func snapshot(_ folder: String, on host: any ProjectHost) async -> String? {
        let script = withOwnIndex("git add -A . >/dev/null 2>&1 && git write-tree")
        guard let result = try? await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(120)), result.status == 0 else { return nil }
        let tree = result.output.split(separator: "\n").last.map(String.init) ?? ""
        return tree.count == 40 || tree.count == 64 ? tree : nil
    }

    /// What restoring `tree` would change: the files changed, added or removed since, as `git diff --name-status`.
    public static func changes(since tree: String, in folder: String, on host: any ProjectHost) async -> [String]? {
        let script = withOwnIndex("git add -A . >/dev/null 2>&1 && git diff --name-status " + Shell.quote(tree) + #" "$(git write-tree)""#)
        guard let result = try? await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(120)), result.status == 0 else { return nil }
        return result.output.split(separator: "\n").map(String.init).filter { $0.contains("\t") }
    }

    /// The working copy's changes since `tree` as a patch — new files included, a binary file named only — cut at
    /// `limit` characters.
    public static func diff(since tree: String, in folder: String, on host: any ProjectHost, limit: Int = 60_000) async -> String? {
        let script = withOwnIndex("git add -A . >/dev/null 2>&1 && git diff --stat " + Shell.quote(tree) + #" "$(git write-tree)" && git diff "# + Shell.quote(tree) + #" "$(git write-tree)""#)
        guard let result = try? await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(120), limit: limit * 2), result.status == 0 else { return nil }
        let text = result.output
        return text.count > limit ? String(text.prefix(limit)) + "\n[the diff goes on; read the files themselves for the rest]" : text
    }

    /// Puts the working copy back as `tree` had it: files changed since come back, files made since go.
    public static func restore(_ tree: String, in folder: String, on host: any ProjectHost) async throws {
        let body = [
            "git add -A . >/dev/null 2>&1",
            #"current="$(git write-tree)""#,
            "git diff --name-only -z --diff-filter=A " + Shell.quote(tree) + #" "$current" | xargs -0 rm -f --"#,
            "git read-tree " + Shell.quote(tree),
            "git checkout-index -a -f",
        ].joined(separator: " && ")
        let result = try await host.run("sh -c " + Shell.quote(withOwnIndex(body)), in: folder, timeout: .seconds(300))
        guard result.status == 0 else { throw CheckpointError(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

public struct CheckpointError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message.isEmpty ? "The files couldn’t be brought back." : message }
}
