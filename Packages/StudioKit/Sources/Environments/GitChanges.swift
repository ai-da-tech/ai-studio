import Foundation

/// A file changed in a repository's working copy, as `git status` tells it.
public struct ChangedFile: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case modified, added, deleted, renamed, untracked, conflicted
    }

    /// Relative to the repository.
    public let path: String
    /// The path before a rename.
    public let oldPath: String?
    public let kind: Kind
    /// Whether the whole change is in the index: accepted, with nothing changed since.
    public let isStaged: Bool
    public var id: String { path }

    /// The letter VS Code and JetBrains show: M, A, D, R, U for untracked, ! for a conflict.
    public var letter: String { kind.letter }
}

extension ChangedFile.Kind {
    public var letter: String {
        switch self {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .untracked: "U"
        case .conflicted: "!"
        }
    }
}

/// One line of a diff, with its numbers in the old and the new file.
public struct DiffLine: Hashable, Sendable {
    public enum Kind: Sendable {
        case context, added, removed
        /// `@@ -1,4 +1,5 @@ func main()`.
        case hunk
        /// "\ No newline at end of file" and the like.
        case note
    }

    public let kind: Kind
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?

    public init(kind: Kind, text: String, oldNumber: Int?, newNumber: Int?) {
        self.kind = kind
        self.text = text
        self.oldNumber = oldNumber
        self.newNumber = newNumber
    }
}

public struct FileDiff: Sendable, Equatable {
    public let lines: [DiffLine]
    public let isBinary: Bool
    public init(lines: [DiffLine], isBinary: Bool) {
        self.lines = lines
        self.isBinary = isBinary
    }

    public var added: Int { lines.count { $0.kind == .added } }
    public var removed: Int { lines.count { $0.kind == .removed } }
}

/// What has changed in a repository on the project's host, read with git there.
public enum GitChanges {
    /// Before a git command that only reads: no optional locks. `git status` and `git diff` otherwise refresh the
    /// index and hold `index.lock` while they do, and an agent's or the user's `git commit` or `git add` at that
    /// moment fails with "Unable to create '…/index.lock': File exists" (the user, 2026-12-15).
    public static let readsOnly = "export GIT_OPTIONAL_LOCKS=0; "

    /// The working copy's changes against HEAD; empty for a clean one, an error where git or the repository
    /// isn't there.
    public static func files(in repository: String, on host: any ProjectHost) async throws -> [ChangedFile] {
        let result = try await host.run(readsOnly + "git status --porcelain=v1 -z --untracked-files=all", in: repository, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return parseStatus(result.output)
    }

    /// What .gitignore and the like keep out of git, relative to the repository: a folder ignored whole once, ending
    /// in `/`, rather than each file in it.
    public static func ignored(in repository: String, on host: any ProjectHost) async throws -> [String] {
        let result = try await host.run(readsOnly + "git ls-files -z --others --ignored --exclude-standard --directory", in: repository, timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return result.output.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
    }

    /// A file's diff against HEAD, staged and not; an untracked file shows whole as added.
    public static func diff(of file: ChangedFile, in repository: String, on host: any ProjectHost) async throws -> FileDiff {
        let path = Shell.quote(file.path)
        let command = switch file.kind {
        case .untracked: "git diff --no-color --no-index -- /dev/null \(path)"
        case .added: "git diff --no-color --cached -- \(path)"
        // A repository without commits has no HEAD to compare with.
        default: "git rev-parse -q --verify HEAD >/dev/null && git diff --no-color HEAD -M -- \(file.oldPath.map { Shell.quote($0) + " " } ?? "")\(path) || git diff --no-color --cached -- \(path)"
        }
        let result = try await host.run(readsOnly + command, in: repository, timeout: .seconds(60))
        // `git diff --no-index` exits with 1 when the files differ.
        guard result.status == 0 || result.status == 1 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return parseDiff(result.output)
    }

    /// The file as HEAD has it and as the working copy has it — nil where one has none — for colouring a diff.
    /// Files over `limit` bytes come back as nil.
    public static func versions(of file: ChangedFile, in repository: String, on host: any ProjectHost, limit: Int = 2_000_000) async -> (old: String?, new: String?) {
        var old: String?
        if file.kind != .untracked, file.kind != .added {
            let path = file.oldPath ?? file.path
            let result = try? await host.run("git cat-file -s HEAD:\(Shell.quote(path)) && git show HEAD:\(Shell.quote(path))", in: repository, timeout: .seconds(60))
            if let result, result.status == 0 {
                let lines = result.output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                if let size = Int(lines.first ?? ""), size <= limit { old = lines.count > 1 ? String(lines[1]) : "" }
            }
        }
        var new: String?
        if file.kind != .deleted, let data = try? await host.read((repository as NSString).appendingPathComponent(file.path)), data.count <= limit {
            new = String(decoding: data, as: UTF8.self)
        }
        return (old, new)
    }

    /// Accepts the change: it goes into the index, a deletion too.
    public static func stage(_ file: ChangedFile, in repository: String, on host: any ProjectHost) async throws {
        try await stage([file], in: repository, on: host)
    }

    /// Accepts these changes in as few git calls as their paths allow: one a file, after one another, made
    /// "accept everything" slow on a big change (the user, 2026-12-14).
    public static func stage(_ files: [ChangedFile], in repository: String, on host: any ProjectHost) async throws {
        for paths in batches(files) {
            try await run("git add -A -- \(paths)", in: repository, on: host)
        }
    }

    /// Takes the change out of the index; the working copy keeps it.
    public static func unstage(_ file: ChangedFile, in repository: String, on host: any ProjectHost) async throws {
        try await unstage([file], in: repository, on: host)
    }

    /// Takes these changes out of the index in as few git calls as their paths allow.
    public static func unstage(_ files: [ChangedFile], in repository: String, on host: any ProjectHost) async throws {
        for paths in batches(files) {
            // Without a commit there is no HEAD to restore the index from.
            try await run("if git rev-parse -q --verify HEAD >/dev/null; then git restore --staged -- \(paths); else git rm -q --cached -- \(paths); fi", in: repository, on: host)
        }
    }

    /// The files' paths, a renamed one's old path too, quoted for a shell, in pieces short enough for a command line.
    static func batches(_ files: [ChangedFile]) -> [String] {
        var pieces: [String] = [], current: [String] = [], length = 0
        for path in files.flatMap({ [$0.oldPath].compactMap { $0 } + [$0.path] }).map(Shell.quote) {
            if length + path.count > 60_000, !current.isEmpty {
                pieces.append(current.joined(separator: " "))
                current = []
                length = 0
            }
            current.append(path)
            length += path.count + 1
        }
        if !current.isEmpty { pieces.append(current.joined(separator: " ")) }
        return pieces
    }

    /// Throws the change away: the file goes back to HEAD, or away when HEAD hasn't it.
    public static func revert(_ file: ChangedFile, in repository: String, on host: any ProjectHost) async throws {
        let path = Shell.quote(file.path)
        let command = switch file.kind {
        case .untracked: "rm -rf -- \(path)"
        case .added: "git rm -q -f -- \(path)"
        case .renamed: "git rm -q -f -- \(path) && git restore --staged --worktree --source=HEAD -- \(Shell.quote(file.oldPath ?? file.path))"
        default: "git restore --staged --worktree --source=HEAD -- \(path)"
        }
        try await run(command, in: repository, on: host)
    }

    /// Runs a git call; one that met the index locked — by the changes' periodic read or a commit going on at the
    /// same moment (the user, 2026-12-14: an error after Commit and Push) — is tried again a few times.
    private static func run(_ command: String, in repository: String, on host: any ProjectHost) async throws {
        var attempt = 0
        while true {
            let result = try await host.run(command, in: repository, timeout: .seconds(60))
            if result.status == 0 { return }
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            attempt += 1
            guard isLocked(output), attempt < 6 else { throw HostFailure(output) }
            try await Task.sleep(for: .milliseconds(150 * attempt))
        }
    }

    /// Whether git failed for another git process holding the index.
    static func isLocked(_ output: String) -> Bool {
        output.contains("index.lock") && (output.contains("File exists") || output.contains("Another git process"))
    }

    /// `git status --porcelain=v1 -z`: `XY path\0`, a rename followed by its old path.
    static func parseStatus(_ output: String) -> [ChangedFile] {
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        var files: [ChangedFile] = []
        while let field = fields.popFirst() {
            guard field.count > 3 else { continue }
            let index = field.index(field.startIndex, offsetBy: 2)
            let x = field.first!, y = field[field.index(after: field.startIndex)]
            let path = String(field[field.index(after: index)...])
            var oldPath: String?
            if x == "R" || x == "C" { oldPath = fields.popFirst() }
            let kind: ChangedFile.Kind
            switch (x, y) {
            case ("?", "?"): kind = .untracked
            case ("U", _), (_, "U"), ("A", "A"), ("D", "D"): kind = .conflicted
            case ("R", _), ("C", _): kind = .renamed
            case ("A", _): kind = .added
            case ("D", _), (_, "D"): kind = .deleted
            default: kind = .modified
            }
            files.append(ChangedFile(path: path, oldPath: oldPath, kind: kind, isStaged: x != " " && x != "?" && y == " "))
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// A unified diff, its headers dropped, each line numbered as in the old and the new file.
    static func parseDiff(_ output: String) -> FileDiff {
        var lines: [DiffLine] = []
        var old = 0, new = 0
        var inHunk = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Binary files ") { return FileDiff(lines: [], isBinary: true) }
            if line.hasPrefix("@@") {
                if let match = line.firstMatch(of: /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/) {
                    old = Int(match.1) ?? 0
                    new = Int(match.2) ?? 0
                }
                inHunk = true
                lines.append(DiffLine(kind: .hunk, text: String(line), oldNumber: nil, newNumber: nil))
                continue
            }
            guard inHunk else { continue }
            switch line.first {
            case "+":
                lines.append(DiffLine(kind: .added, text: String(line.dropFirst()), oldNumber: nil, newNumber: new))
                new += 1
            case "-":
                lines.append(DiffLine(kind: .removed, text: String(line.dropFirst()), oldNumber: old, newNumber: nil))
                old += 1
            case " ":
                lines.append(DiffLine(kind: .context, text: String(line.dropFirst()), oldNumber: old, newNumber: new))
                old += 1
                new += 1
            case "\\":
                lines.append(DiffLine(kind: .note, text: String(line.dropFirst(2)), oldNumber: nil, newNumber: nil))
            default:
                // The next file's header, or the output's last empty line.
                inHunk = line.hasPrefix("diff ") ? false : inHunk
            }
        }
        return FileDiff(lines: lines, isBinary: false)
    }
}

/// A diff in two columns: the old file on the left, the new on the right, removed lines beside the added ones
/// that replace them.
public enum SideBySide {
    public struct Row: Hashable, Sendable {
        public let left: DiffLine?
        public let right: DiffLine?
        /// A hunk's header across both sides.
        public let hunk: DiffLine?
    }

    public static func rows(_ diff: FileDiff) -> [Row] {
        var rows: [Row] = []
        var removed: [DiffLine] = [], added: [DiffLine] = []
        func flush() {
            for index in 0..<max(removed.count, added.count) {
                rows.append(Row(left: index < removed.count ? removed[index] : nil, right: index < added.count ? added[index] : nil, hunk: nil))
            }
            removed = []
            added = []
        }
        for line in diff.lines {
            switch line.kind {
            case .removed: removed.append(line)
            case .added: added.append(line)
            case .context:
                flush()
                rows.append(Row(left: line, right: line, hunk: nil))
            case .hunk, .note:
                flush()
                rows.append(Row(left: nil, right: nil, hunk: line))
            }
        }
        flush()
        return rows
    }
}

/// How the file tree marks what git says, as VS Code's explorer does: each changed file by its kind, and each folder
/// that holds changes by the weightiest of them — a conflict over a change, a change over a new file, a new file
/// over a deletion; what git ignores, dimmed. Paths are full paths on the host, without a trailing slash.
public struct GitDecorations: Equatable, Sendable {
    public private(set) var files: [String: ChangedFile.Kind] = [:]
    public private(set) var folders: [String: ChangedFile.Kind] = [:]
    /// Ignored files and folders; what is inside an ignored folder is ignored too.
    public private(set) var ignored: Set<String> = []

    public init() {}

    public init(_ repositories: [(root: String, files: [ChangedFile])], ignored: [String: [String]] = [:]) {
        for (root, paths) in ignored {
            let root = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
            for path in paths {
                let full = root + "/" + path
                self.ignored.insert(full.hasSuffix("/") ? String(full.dropLast()) : full)
            }
        }
        for (root, changed) in repositories {
            let root = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
            for file in changed {
                let path = root + "/" + file.path
                files[path] = file.kind
                // Every folder between the file and the repository; the repository's own row says its count.
                var folder = (path as NSString).deletingLastPathComponent
                while folder.count > root.count, folder.hasPrefix(root) {
                    if folders[folder].map({ Self.weight($0) < Self.weight(file.kind) }) ?? true { folders[folder] = file.kind }
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
        }
    }

    public var isEmpty: Bool { files.isEmpty }

    public func kind(of path: String, isFolder: Bool) -> ChangedFile.Kind? {
        isFolder ? folders[path] : files[path]
    }

    /// Whether git leaves it out: it or a folder it is in is ignored.
    public func isIgnored(_ path: String) -> Bool {
        guard !ignored.isEmpty else { return false }
        var path = path
        while path.count > 1 {
            if ignored.contains(path) { return true }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    static func weight(_ kind: ChangedFile.Kind) -> Int {
        switch kind {
        case .conflicted: 4
        case .modified, .renamed: 3
        case .added, .untracked: 2
        case .deleted: 1
        }
    }
}
