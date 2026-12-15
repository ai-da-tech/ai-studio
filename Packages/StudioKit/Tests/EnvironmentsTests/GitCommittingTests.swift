import Foundation
import Testing
@testable import Environments

@Suite struct GitCommittingTests {
    private struct Repo {
        let root: URL
        let folder: String
        let host = LocalHost()
        var repository: GitRepository { GitRepository(root: folder, host: host) }

        init() async throws {
            root = FileManager.default.temporaryDirectory.appending(path: "gitcommit-\(UUID().uuidString.prefix(8))")
            folder = root.path(percentEncoded: false)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let lines = (1...30).map { "line \($0)" }.joined(separator: "\\n")
            try await sh("git init -q -b main && git config user.email t@t && git config user.name t && git config commit.gpgsign false && printf '\(lines)\\n' > a.txt && printf 'b\\n' > b.txt && git add -A && git commit -qm init")
        }

        @discardableResult
        func sh(_ command: String) async throws -> String {
            try await host.run(command, in: folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func file(_ path: String) async throws -> ChangedFile {
            try #require(try await GitChanges.files(in: folder, on: host).first { $0.path == path })
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func parsesHunksAndKeepsSomeWithTheirStartsMoved() {
        let text = """
        diff --git a/a.txt b/a.txt
        index 1..2 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1,3 +1,4 @@ top
         one
        +ONE
         two
         three
        @@ -10,3 +11,2 @@
         ten
        -eleven
         twelve
        @@ -20,2 +20,3 @@
         twenty
        +TWENTY
         twenty-one

        """
        let patch = FilePatch.parse(text)
        #expect(patch.header.count == 4 && patch.hunks.count == 3 && !patch.isBinary)
        #expect(patch.hunks[0].context == " top" && patch.hunks[0].lines.dropFirst().first?.newNumber == 1)
        #expect(patch.keeping([]) == nil)
        // Without the first hunk (one line added) the later ones start a line earlier in the new file.
        let kept = patch.keeping([1, 2])
        #expect(kept != nil)
        #expect(kept?.contains("@@ -10,3 +10,2 @@") == true)
        #expect(kept?.contains("@@ -20,2 +19,3 @@") == true)
        #expect(kept?.contains("+ONE") == false)
    }

    @Test func aPartialCommitTakesTheChosenHunksAndLeavesTheRestAndTheIndexAlone() async throws {
        let repo = try await Repo()
        defer { repo.remove() }
        // Two hunks far apart in a.txt; b.txt staged by the user; c.txt new.
        try await repo.sh("sed -i '' 's/^line 2$/LINE 2/; s/^line 28$/LINE 28/' a.txt && printf 'B\\n' > b.txt && git add b.txt && printf 'c\\n' > c.txt")
        let a = try await repo.file("a.txt")
        let patch = try await repo.repository.patch(of: a)
        #expect(patch.hunks.count == 2)
        let c = try await repo.file("c.txt")
        try await repo.repository.commit([CommitPart(file: a, patch: patch.keeping([1])), CommitPart(file: c)], message: "part")

        #expect(try await repo.sh("git log --format=%s") == "part\ninit")
        #expect(try await repo.sh("git show --name-only --format= HEAD | sort") == "a.txt\nc.txt")
        #expect(try await repo.sh("git show HEAD:a.txt | sed -n '2p;28p'") == "line 2\nLINE 28")
        // The working copy keeps everything; a.txt's first hunk is left to commit, b.txt still staged.
        #expect(try await repo.sh("sed -n '2p;28p' a.txt") == "LINE 2\nLINE 28")
        let status = try await repo.sh("git status --porcelain")
        #expect(status.hasPrefix("M a.txt") && status.contains("M  b.txt") && !status.contains("c.txt"))

        // Amend with the rest of a.txt and a new message.
        let rest = try await repo.file("a.txt")
        try await repo.repository.commit([CommitPart(file: rest)], message: "all of a", amend: true)
        #expect(try await repo.sh("git log --format=%s") == "all of a\ninit")
        #expect(try await repo.repository.lastMessage() == "all of a")
        #expect(try await repo.sh("git status --porcelain") == "M  b.txt")
    }

    @Test func aNewFileCanBeCommittedInPart() async throws {
        let repo = try await Repo()
        defer { repo.remove() }
        try await repo.sh("printf 'x\\ny\\n' > n.txt")
        let n = try await repo.file("n.txt")
        let patch = try await repo.repository.patch(of: n)
        #expect(patch.hunks.count == 1 && patch.hunks[0].lines.count == 3)
        try await repo.repository.commit([CommitPart(file: n, patch: patch.keeping([0]))], message: "new")
        #expect(try await repo.sh("git show HEAD:n.txt") == "x\ny")
        #expect(try await repo.sh("git status --porcelain").isEmpty)
    }

    /// A file in conflict never goes in, even read before it came into conflict; nothing is left in the temporary folder.
    @Test func aFileInConflictIsRefused() async throws {
        let repo = try await Repo()
        defer { repo.remove() }
        try await repo.sh("git checkout -q -b other && printf 'other\\n' > b.txt && git commit -qam other && git checkout -q main && printf 'main\\n' > b.txt && git commit -qam main && (git merge -q other || true)")
        let b = try await repo.file("b.txt")
        #expect(b.kind == .conflicted)
        await #expect(throws: HostFailure.self) { try await repo.repository.commit([CommitPart(file: b)], message: "x") }
        let stale = ChangedFile(path: "b.txt", oldPath: nil, kind: .modified, isStaged: false)
        await #expect(throws: HostFailure.self) { try await repo.repository.commit([CommitPart(file: stale)], message: "x") }
        #expect(try await repo.sh("git log -1 --format=%s") == "main")
    }

    @Test func stashesGoAsideComeBackAndGo() async throws {
        let repo = try await Repo()
        defer { repo.remove() }
        #expect(try await repo.repository.stashes().isEmpty)
        try await repo.sh("printf 'B\\n' > b.txt && printf 'n\\n' > new.txt")
        try await repo.repository.stash(message: "work in progress", includeUntracked: true)
        #expect(try await repo.sh("git status --porcelain").isEmpty)
        var stashes = try await repo.repository.stashes()
        #expect(stashes.count == 1 && stashes[0].ref == "stash@{0}" && stashes[0].message.hasSuffix("work in progress"))
        #expect(await repo.repository.untrackedFiles(in: stashes[0]) == ["new.txt"])
        let details = try await repo.repository.details(of: stashes[0].entry)
        #expect(details.files.map(\.path) == ["b.txt"])

        try await repo.repository.applyStash(stashes[0], pop: false)
        #expect(try await repo.sh("cat b.txt new.txt") == "B\nn")
        #expect(try await repo.repository.stashes().count == 1)
        try await repo.sh("git checkout -q -- b.txt && rm new.txt")
        stashes = try await repo.repository.stashes()
        try await repo.repository.branch("from-stash", from: stashes[0])
        #expect(try await repo.repository.state().branch == "from-stash")
        #expect(try await repo.sh("cat b.txt") == "B")
        #expect(try await repo.repository.stashes().isEmpty)

        try await repo.repository.stash(message: "", includeUntracked: true)
        try await repo.repository.dropStash(try #require(try await repo.repository.stashes().first))
        #expect(try await repo.repository.stashes().isEmpty)
    }
}
