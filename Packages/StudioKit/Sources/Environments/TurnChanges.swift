import BuiltinTools
import Foundation

extension Checkpoints {
    private static func valid(_ tree: String) -> Bool {
        (tree.count == 40 || tree.count == 64) && tree.allSatisfy(\.isHexDigit)
    }

    private static func checkedPath(_ path: String) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git"
              }) else { throw CheckpointError("Invalid repository path.") }
        return Shell.quote(path)
    }

    public static func paths(from before: String, to after: String, in folder: String, on host: any ProjectHost) async throws -> [String] {
        guard valid(before), valid(after) else { throw CheckpointError("Invalid checkpoint.") }
        let result = try await host.run("git diff --no-ext-diff --no-renames --name-only -z \(before) \(after) --",
                                        in: folder, timeout: .seconds(60), limit: 2_000_000)
        guard result.status == 0, result.output.isEmpty || result.output.last == "\0" else {
            throw CheckpointError("The complete file list is unavailable.")
        }
        return result.output.split(separator: "\0").map(String.init)
    }

    public static func patch(_ path: String, from before: String, to after: String, in folder: String, on host: any ProjectHost) async throws -> String {
        guard valid(before), valid(after) else { throw CheckpointError("Invalid checkpoint.") }
        let file = try checkedPath(path)
        let result = try await host.run("git --literal-pathspecs diff --no-ext-diff --no-textconv --no-renames \(before) \(after) -- \(file)",
                                        in: folder, timeout: .seconds(60), limit: 120_000)
        guard result.status == 0 else { throw CheckpointError(result.output) }
        return result.output
    }

    /// The file must still match the end of the selected turn. Leave the user's index untouched.
    public static func restoreFile(_ path: String, from before: String, matching after: String,
                                   in folder: String, on host: any ProjectHost) async throws {
        guard valid(before), valid(after), before != after else { throw CheckpointError("Invalid checkpoint.") }
        let file = try checkedPath(path)
        let body = """
        set -e
        test -z "$(git rev-parse --show-prefix)"
        export GIT_LITERAL_PATHSPECS=1
        git read-tree \(after)
        old=$(git ls-tree \(before) -- \(file))
        new=$(git ls-tree \(after) -- \(file))
        test "$old" != "$new"
        case "$old" in ''|100644*|100755*) ;; *) exit 1 ;; esac
        case "$new" in
          '') test ! -e \(file) && test ! -L \(file) || exit 1 ;;
          100644*|100755*) test -f \(file) && test ! -L \(file) || exit 1
            git diff --quiet --no-ext-diff \(after) -- \(file) ;;
          *) exit 1 ;;
        esac
        git restore --source=\(before) --worktree -- \(file)
        """
        let script = "index=$(mktemp) || exit 1; trap 'rm -f \"$index\"' EXIT; export GIT_INDEX_FILE=\"$index\"; " + body
        let result = try await host.run("sh -c " + Shell.quote(script), in: folder, timeout: .seconds(90))
        guard result.status == 0 else { throw CheckpointError("The file changed or cannot be restored safely.") }
    }
}
