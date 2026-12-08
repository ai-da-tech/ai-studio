import Foundation

/// A file's history in git on the project's host: the commits that changed it, what each changed, the file as it
/// was then, and bringing an old version back.
public enum GitHistory {
    public struct Commit: Hashable, Sendable, Identifiable {
        public let hash: String
        public let short: String
        public let author: String
        public let date: Date?
        public let subject: String
        /// The file's path in this commit, which differs from today's before a rename.
        public let path: String
        public var id: String { hash }
    }

    /// Where the file is in its repository: the repository's top folder and the path inside it.
    public struct Place: Sendable, Equatable {
        public let repository: String
        public let path: String
    }

    public static func place(of file: String, on host: any ProjectHost) async throws -> Place {
        let folder = (file as NSString).deletingLastPathComponent
        let top = try await output("git rev-parse --show-toplevel", in: folder, on: host)
        // Symlinked folders, as /tmp on macOS, give git's real path; compare by the file's name from there.
        let prefix = top.hasSuffix("/") ? top : top + "/"
        let path: String
        if file.hasPrefix(prefix) {
            path = String(file.dropFirst(prefix.count))
        } else {
            path = try await output("git ls-files --full-name -- \(Shell.quote((file as NSString).lastPathComponent))", in: folder, on: host)
                .split(separator: "\n").first.map(String.init) ?? (file as NSString).lastPathComponent
        }
        return Place(repository: top, path: path)
    }

    /// The commits that changed the file, newest first, following it across renames; at most `limit`.
    public static func log(of place: Place, on host: any ProjectHost, limit: Int = 200) async throws -> [Commit] {
        // %x1e ends a commit, %x1f separates its fields; --name-only adds the file's path at that commit.
        let format = "%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s"
        let text = try await output("git log --follow --name-only -n \(limit) --format='\(format)' -- \(Shell.quote(place.path))", in: place.repository, on: host)
        return parseLog(text, current: place.path)
    }

    static func parseLog(_ text: String, current: String) -> [Commit] {
        let dates = ISO8601DateFormatter()
        return text.split(separator: "\u{1e}").compactMap { record in
            let lines = record.split(separator: "\n", omittingEmptySubsequences: true)
            guard let head = lines.first else { return nil }
            let fields = head.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 5 else { return nil }
            let path = lines.dropFirst().last.map(String.init) ?? current
            return Commit(hash: fields[0], short: fields[1], author: fields[2], date: dates.date(from: fields[3]),
                          subject: fields[4...].joined(separator: "\u{1f}"), path: path)
        }
    }

    /// What the commit changed in the file; `wholeFile` puts every line of the file around the changes.
    public static func diff(of commit: Commit, in place: Place, on host: any ProjectHost, wholeFile: Bool = false) async throws -> FileDiff {
        let context = wholeFile ? " --unified=1000000" : ""
        let text = try await output("git show --format= --no-color --find-renames\(context) \(Shell.quote(commit.hash)) -- \(Shell.quote(commit.path))", in: place.repository, on: host)
        return GitChanges.parseDiff(text)
    }

    /// The file as the commit left it.
    public static func contents(at commit: Commit, in place: Place, on host: any ProjectHost) async throws -> String {
        let result = try await host.run("git show \(Shell.quote("\(commit.hash):\(commit.path)"))", in: place.repository, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output
    }

    /// Puts the file back as the commit left it, in the working copy; the change shows in Changes to accept or not.
    public static func restore(_ commit: Commit, in place: Place, on host: any ProjectHost) async throws {
        let target = Shell.quote(place.path)
        // Before a rename the old path is checked out; its contents go to today's path.
        let command = commit.path == place.path
            ? "git checkout \(Shell.quote(commit.hash)) -- \(target)"
            : "git show \(Shell.quote("\(commit.hash):\(commit.path)")) > \(target)"
        _ = try await output(command, in: place.repository, on: host)
    }

    private static func output(_ command: String, in folder: String, on host: any ProjectHost) async throws -> String {
        let result = try await host.run(command, in: folder, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
