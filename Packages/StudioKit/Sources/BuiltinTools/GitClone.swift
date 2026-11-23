import Foundation

/// Clones a git repository into a folder on this Mac, for a new project.
public enum GitClone {
    public struct Failure: LocalizedError {
        public let output: String
        public var errorDescription: String? { output.isEmpty ? String(localized: "git clone failed.") : output }
    }

    /// Clones `url` into `folder`, which must not exist yet. Uses the user's git and its credentials.
    public static func clone(_ url: String, into folder: URL, timeout: Duration = .seconds(600)) async throws {
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let result = try await ProcessRunner.run(
            "/usr/bin/git",
            ["clone", "--", url, folder.path(percentEncoded: false)],
            timeout: timeout,
            limit: 20_000
        )
        guard result.status == 0, !result.timedOut else {
            throw Failure(output: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
