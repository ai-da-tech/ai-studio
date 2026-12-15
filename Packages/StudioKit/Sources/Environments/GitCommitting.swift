import Foundation

/// A file's changes against HEAD as git prints them: its header and its hunks, each of which a commit can take
/// or leave.
public struct FilePatch: Sendable, Equatable {
    public struct Hunk: Sendable, Equatable, Identifiable {
        public let id: Int
        public let oldStart: Int
        public let oldCount: Int
        public let newStart: Int
        public let newCount: Int
        /// Whatever follows the second `@@`: the function the hunk is in.
        public let context: String
        /// The hunk's lines as git prints them, each with its ` `, `+`, `-` or `\` first.
        public let body: [String]
        /// The lines numbered, for showing.
        public let lines: [DiffLine]
    }

    /// `diff --git`, `index`, `---`, `+++` and the like.
    public let header: [String]
    public let hunks: [Hunk]
    public let isBinary: Bool

    /// The patch with only the hunks chosen, their new starts moved for the ones left out, as `git apply`
    /// takes it. Nil when nothing is chosen.
    public func keeping(_ chosen: Set<Int>) -> String? {
        let kept = hunks.filter { chosen.contains($0.id) }
        guard !kept.isEmpty else { return nil }
        var text = header.joined(separator: "\n") + "\n"
        var shift = 0
        for hunk in kept {
            let start = hunk.oldCount == 0 ? hunk.oldStart + 1 : hunk.oldStart
            let newStart = hunk.newCount == 0 ? start + shift - 1 : start + shift
            text += "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(max(newStart, 0)),\(hunk.newCount) @@\(hunk.context)\n"
            text += hunk.body.joined(separator: "\n") + "\n"
            shift += hunk.newCount - hunk.oldCount
        }
        return text
    }

    public static func parse(_ text: String) -> FilePatch {
        var header: [String] = []
        var hunks: [Hunk] = []
        var current: (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, context: String, header: String, body: [String])?
        func close() {
            guard let hunk = current else { return }
            let numbered = GitChanges.parseDiff(([hunk.header] + hunk.body).joined(separator: "\n"))
            hunks.append(Hunk(id: hunks.count, oldStart: hunk.oldStart, oldCount: hunk.oldCount, newStart: hunk.newStart,
                              newCount: hunk.newCount, context: hunk.context, body: hunk.body, lines: numbered.lines))
            current = nil
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        for line in lines {
            if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                return FilePatch(header: header, hunks: [], isBinary: true)
            }
            if let match = line.firstMatch(of: /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)$/) {
                close()
                current = (Int(match.1) ?? 0, match.2.flatMap { Int($0) } ?? 1, Int(match.3) ?? 0, match.4.flatMap { Int($0) } ?? 1,
                           String(match.5), line, [])
            } else if current != nil {
                current?.body.append(line)
            } else {
                header.append(line)
            }
        }
        close()
        return FilePatch(header: header, hunks: hunks, isBinary: false)
    }
}

/// A file going into a commit: whole, or only some of its hunks.
public struct CommitPart: Sendable, Equatable {
    public let file: ChangedFile
    /// Nil for the whole file.
    public let patch: String?

    public init(file: ChangedFile, patch: String? = nil) {
        self.file = file
        self.patch = patch
    }
}

/// A stash entry: `stash@{0}` and what it put aside.
public struct GitStash: Hashable, Sendable, Identifiable {
    public let ref: String
    public let hash: String
    public let parent: String
    public let message: String
    public let date: Date
    public var id: String { hash }

    /// The stash as a commit, for the Log's details: its files against the commit it was made on.
    public var entry: GitLogEntry {
        GitLogEntry(hash: hash, parents: [parent], author: "", date: date, subject: message)
    }
}

extension GitRepository {
    // MARK: Commit

    /// The working copy's changes, as the Changes panel lists them.
    public func changedFiles() async throws -> [ChangedFile] {
        try await GitChanges.files(in: root, on: host)
    }

    /// The file's changes against HEAD, to choose hunks from; an untracked file is one hunk adding it all.
    public func patch(of file: ChangedFile) async throws -> FilePatch {
        let path = Shell.quote(file.path)
        let command = switch file.kind {
        case .untracked: "git diff --no-color --no-ext-diff --no-index -- /dev/null \(path)"
        default: "if git rev-parse -q --verify HEAD >/dev/null; then git diff --no-color --no-ext-diff HEAD -- \(path); else git diff --no-color --no-ext-diff --cached -- \(path); fi"
        }
        // `git diff --no-index` exits with 1 when the files differ.
        return FilePatch.parse(try await large(GitChanges.readsOnly + command, allowing: [0, 1]))
    }

    /// The last commit's whole message, for Amend.
    public func lastMessage() async throws -> String {
        try await git("log -1 --format=%B").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Commits the parts chosen — whole files from the working copy, or some of a file's hunks — as JetBrains
    /// does: in an index of its own built from HEAD, so what the user staged for other files stays staged.
    /// Afterwards the committed files' index entries match the new HEAD, so what was left out shows unstaged.
    /// A file still in conflict is refused: committed, its conflict markers would go in as settled. The commit
    /// made, an index that couldn't be brought in line throws `IndexNotSynced` — the commit is not to be made again.
    public func commit(_ parts: [CommitPart], message: String, amend: Bool = false) async throws {
        if let conflicted = parts.first(where: { $0.file.kind == .conflicted }) {
            throw HostFailure(String(localized: "\(conflicted.file.path) is still in conflict: settle it first (Merge…, Yours or Theirs)."))
        }
        let touched = parts.flatMap { [$0.file.oldPath].compactMap { $0 } + [$0.file.path] }
        // Git's own word too: a file may have come into conflict since the window read it.
        if !touched.isEmpty {
            let unmerged = try await git("diff --name-only --diff-filter=U -- \(touched.map(Shell.quote).joined(separator: " "))")
                .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            if let first = unmerged.first {
                throw HostFailure(String(localized: "\(first) is still in conflict: settle it first (Merge…, Yours or Theirs)."))
            }
        }
        let folder = try await git(raw: "mktemp -d").trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await host.write(Data(message.utf8), to: folder + "/message")
            var whole: [String] = []
            var patches: [String] = []
            for (number, part) in parts.enumerated() {
                let paths = [part.file.oldPath].compactMap { $0 } + [part.file.path]
                if let patch = part.patch {
                    let file = "\(folder)/\(number).patch"
                    try await host.write(Data(patch.utf8), to: file)
                    patches.append(file)
                } else {
                    whole += paths
                }
            }
            let index = Shell.quote(folder + "/index")
            var script = [
                "set -e",
                "export GIT_INDEX_FILE=\(index)",
                "if git rev-parse -q --verify HEAD >/dev/null; then git read-tree HEAD; else git read-tree --empty; fi",
            ]
            if !whole.isEmpty { script.append("git add -A -- \(whole.map(Shell.quote).joined(separator: " "))") }
            for patch in patches { script.append("git apply --cached --whitespace=nowarn \(Shell.quote(patch))") }
            script.append("GIT_EDITOR=true git commit -q\(amend ? " --amend" : "") -F \(Shell.quote(folder + "/message"))")
            _ = try await git(raw: script.joined(separator: "\n"), timeout: .seconds(300))
        } catch {
            // The temporary folder goes whatever failed: writing the message or a patch, or the commit itself.
            _ = try? await git(raw: "rm -rf \(Shell.quote(folder))")
            throw error
        }
        _ = try? await git(raw: "rm -rf \(Shell.quote(folder))")
        guard !touched.isEmpty else { return }
        do {
            _ = try await git("reset -q -- \(touched.map(Shell.quote).joined(separator: " "))")
        } catch {
            throw IndexNotSynced(reason: error.localizedDescription)
        }
    }

    /// The commit was made, but the committed files' index entries couldn't be brought in line with it: they may
    /// show as changed still. Not a failed commit — making it again would make a second one.
    public struct IndexNotSynced: LocalizedError {
        public let reason: String
        public var errorDescription: String? {
            String(localized: "Committed, but the index couldn’t be brought in line with the commit (\(reason)); the files may show as changed until git reset is run on them.")
        }
    }

    // MARK: Stash

    public func stashes() async throws -> [GitStash] {
        let output = try await git("stash list --format='%gd%x00%H%x00%P%x00%ct%x00%gs'")
        return Self.parseStashes(output)
    }

    /// Puts the working copy's changes aside, new files too when asked.
    public func stash(message: String, includeUntracked: Bool) async throws {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await git("stash push\(includeUntracked ? " --include-untracked" : "")\(text.isEmpty ? "" : " -m \(Shell.quote(text))")")
    }

    /// Brings a stash's changes back; `pop` drops it once they are back.
    public func applyStash(_ stash: GitStash, pop: Bool, restoreIndex: Bool = false) async throws {
        _ = try await git("stash \(pop ? "pop" : "apply")\(restoreIndex ? " --index" : "") \(Shell.quote(stash.ref))")
    }

    public func dropStash(_ stash: GitStash) async throws {
        _ = try await git("stash drop \(Shell.quote(stash.ref))")
    }

    /// A new branch at the commit the stash was made on, with its changes back, the stash dropped.
    public func branch(_ name: String, from stash: GitStash) async throws {
        _ = try await git("stash branch \(Shell.quote(name)) \(Shell.quote(stash.ref))")
    }

    /// The new files a stash put aside with `--include-untracked`.
    public func untrackedFiles(in stash: GitStash) async -> [String] {
        guard let output = try? await git("ls-tree -r --name-only -z \(Shell.quote(stash.hash + "^3"))") else { return [] }
        return output.split(separator: "\0").map(String.init).filter { !$0.isEmpty && $0 != "\n" }
    }

    static func parseStashes(_ output: String) -> [GitStash] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 5 else { return nil }
            return GitStash(ref: fields[0], hash: fields[1], parent: fields[2].split(separator: " ").first.map(String.init) ?? "",
                            message: fields[4...].joined(separator: " "), date: Date(timeIntervalSince1970: TimeInterval(fields[3]) ?? 0))
        }
    }
}
