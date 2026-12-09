@testable import Environments
import Store
import Foundation
import Testing

@Suite struct GitChangesTests {
    @Test func statusNamesEachKindOfChange() {
        let output = " M Sources/App.swift\0A  new.txt\0R  renamed.swift\0old name.swift\0?? notes/todo.md\0 D gone.c\0UU both.go\0"
        let files = GitChanges.parseStatus(output)
        #expect(files.map(\.letter) == ["!", "D", "A", "U", "R", "M"])
        let renamed = files.first { $0.path == "renamed.swift" }
        #expect(renamed?.oldPath == "old name.swift" && renamed?.isStaged == true)
        #expect(GitChanges.parseStatus("MM half.swift\0").first?.isStaged == false)
        #expect(files.first { $0.path == "Sources/App.swift" }?.isStaged == false)
    }

    @Test func theTreeMarksFilesAndTheFoldersHoldingThem() {
        let files = GitChanges.parseStatus(" M Sources/App/main.swift\0?? Sources/App/new.swift\0?? docs/notes.md\0 D old/gone.c\0UU Sources/Kit/both.go\0 M top.txt\0")
        let marks = GitDecorations([(root: "/work/app/", files: files)])
        #expect(marks.kind(of: "/work/app/Sources/App/main.swift", isFolder: false) == .modified)
        #expect(marks.kind(of: "/work/app/Sources/App/new.swift", isFolder: false) == .untracked)
        #expect(marks.kind(of: "/work/app/Sources/App", isFolder: true) == .modified)
        #expect(marks.kind(of: "/work/app/Sources", isFolder: true) == .conflicted)
        #expect(marks.kind(of: "/work/app/docs", isFolder: true) == .untracked)
        #expect(marks.kind(of: "/work/app/old", isFolder: true) == .deleted)
        #expect(marks.kind(of: "/work/app/top.txt", isFolder: false) == .modified)
        // The repository itself and folders outside it aren't marked.
        #expect(marks.kind(of: "/work/app", isFolder: true) == nil && marks.kind(of: "/work", isFolder: true) == nil)
        #expect(marks.kind(of: "/work/app/Sources/Kit/clean.go", isFolder: false) == nil)

        let dimmed = GitDecorations([(root: "/work/app", files: files)], ignored: ["/work/app": [".build/", "Config/secrets.env"]])
        #expect(dimmed.isIgnored("/work/app/.build") && dimmed.isIgnored("/work/app/.build/debug/app"))
        #expect(dimmed.isIgnored("/work/app/Config/secrets.env") && !dimmed.isIgnored("/work/app/Config"))
        #expect(!dimmed.isIgnored("/work/app/Sources/App/main.swift") && !marks.isIgnored("/work/app/.build"))
    }

    @Test func ignoredFilesAreReadFromGit() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ignored-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "build/out"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = LocalHost()
        let path = folder.path(percentEncoded: false)
        _ = try await host.run("git init -q && printf 'build/\\n*.log\\n' > .gitignore && touch build/out/a.o app.log main.c", in: path, timeout: .seconds(120))
        #expect(Set(try await GitChanges.ignored(in: path, on: host)) == ["build/", "app.log"])
    }

    @Test func diffLinesKeepTheirNumbers() {
        let output = """
        diff --git a/main.go b/main.go
        index 1111111..2222222 100644
        --- a/main.go
        +++ b/main.go
        @@ -3,3 +3,4 @@ import "fmt"
         func main() {
        -\tfmt.Println("hi")
        +\tfmt.Println("hello")
        +\tfmt.Println("world")
         }
        \\ No newline at end of file

        """
        let diff = GitChanges.parseDiff(output)
        #expect(diff.lines.map(\.kind) == [.hunk, .context, .removed, .added, .added, .context, .note])
        #expect(diff.lines[2].oldNumber == 4 && diff.lines[2].newNumber == nil)
        #expect(diff.lines[4].newNumber == 5 && diff.lines[4].text == "\tfmt.Println(\"world\")")
        #expect(diff.lines[5].oldNumber == 5 && diff.lines[5].newNumber == 6)
        #expect(diff.added == 2 && diff.removed == 1)
        #expect(GitChanges.parseDiff("Binary files /dev/null and b/icon.png differ\n").isBinary)
    }

    @Test func sideBySidePairsRemovedWithAdded() {
        let diff = GitChanges.parseDiff("@@ -1,4 +1,4 @@\n a\n-b\n-c\n+B\n d\n+e\n")
        let rows = SideBySide.rows(diff)
        #expect(rows.count == 6)
        #expect(rows[0].hunk != nil)
        #expect(rows[2].left?.text == "b" && rows[2].right?.text == "B")
        #expect(rows[3].left?.text == "c" && rows[3].right == nil)
        #expect(rows[5].left == nil && rows[5].right?.text == "e")
    }

    /// A real repository on this Mac: an edit, a new file and a deletion, each with its diff.
    @Test func aRepositoryShowsItsChanges() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.path(percentEncoded: false)
        let host = LocalHost()
        let setup = try await host.run("""
            git init -q && git config user.email t@example.com && git config user.name T && \
            printf 'one\\ntwo\\n' > a.txt && printf 'x\\n' > b.txt && git add . && git commit -qm first && \
            printf 'one\\n2\\n' > a.txt && rm b.txt && printf 'new\\n' > c.txt
            """, in: path, timeout: .seconds(120))
        #expect(setup.status == 0, "\(setup.output)")
        let files = try await GitChanges.files(in: path, on: host)
        try #require(files.map { "\($0.letter) \($0.path)" } == ["M a.txt", "D b.txt", "U c.txt"])
        let edit = try await GitChanges.diff(of: files[0], in: path, on: host)
        #expect(edit.lines.filter { $0.kind != .context && $0.kind != .hunk }.map(\.text) == ["two", "2"])
        let added = try await GitChanges.diff(of: files[2], in: path, on: host)
        #expect(added.lines.last == DiffLine(kind: .added, text: "new", oldNumber: nil, newNumber: 1))
        let deleted = try await GitChanges.diff(of: files[1], in: path, on: host)
        #expect(deleted.removed == 1)
        let versions = await GitChanges.versions(of: files[0], in: path, on: host)
        #expect(versions.old == "one\ntwo\n" && versions.new == "one\n2\n")
        let fresh = await GitChanges.versions(of: files[2], in: path, on: host)
        #expect(fresh.old == nil && fresh.new == "new\n")

        // Accepting goes into the index, and back out; rejecting restores the edit and removes the new file.
        try await GitChanges.stage(files[0], in: path, on: host)
        #expect(try await GitChanges.files(in: path, on: host).first { $0.path == "a.txt" }?.isStaged == true)
        try await GitChanges.unstage(files[0], in: path, on: host)
        #expect(try await GitChanges.files(in: path, on: host).first { $0.path == "a.txt" }?.isStaged == false)
        try await GitChanges.revert(files[0], in: path, on: host)
        try await GitChanges.revert(files[1], in: path, on: host)
        try await GitChanges.revert(files[2], in: path, on: host)
        #expect(try await GitChanges.files(in: path, on: host).isEmpty)
        #expect(try String(contentsOfFile: path + "/a.txt", encoding: .utf8) == "one\ntwo\n")
    }
}

@Suite struct EditorLinkTests {
    @Test func linksOpenTheFileWhereTheProjectIs() {
        #expect(EditorLink.url(path: "/Users/me/app/main.go", line: 12, environment: .local)?.absoluteString == "gram://file/Users/me/app/main.go:12")
        #expect(EditorLink.url(path: "/Users/me/My App/a.swift", environment: .local)?.absoluteString == "gram://file/Users/me/My%20App/a.swift")
        let ssh = ProjectEnvironment.ssh(host: "build.lan", login: SSHLogin(user: "dev", port: 2222))
        #expect(EditorLink.url(path: "/home/dev/svc/main.go", line: 3, environment: ssh)?.absoluteString == "gram://ssh/dev@build.lan:2222/home/dev/svc/main.go:3")
        #expect(EditorLink.url(path: "/home/dev/a", environment: .ssh(host: "box"))?.absoluteString == "gram://ssh/box/home/dev/a")
        #expect(EditorLink.url(path: "/work/a", environment: .sandbox(kit: "")) == nil)
        #expect(EditorLink.url(path: "~/a", environment: .local) == nil)
    }
}

@Suite struct GitCommitsTests {
    @Test func newCommitsOnABranchAreFound() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "commits-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.path(percentEncoded: false)
        let host = LocalHost()
        func git(_ command: String) async throws {
            let result = try await host.run(command, in: path, timeout: .seconds(120))
            #expect(result.status == 0, "\(result.output)")
        }
        try await git("git init -q -b main && git config user.email t@example.com && git config user.name T && git commit -q --allow-empty -m first")
        let first = try await GitCommits.head(of: "", in: path, on: host)
        #expect(first.branch == "main" && first.commit.count == 40)
        try await git("git commit -q --allow-empty -m 'Add cache' && git commit -q --allow-empty -m 'Fix cache'")
        let now = try await GitCommits.head(of: "main", in: path, on: host)
        let new = try await GitCommits.between(first.commit, and: now.commit, in: path, on: host)
        #expect(new.map { String($0.split(separator: " ", maxSplits: 1)[1]) } == ["Fix cache", "Add cache"])
        await #expect(throws: (any Error).self) { try await GitCommits.head(of: "nope", in: path, on: host) }
    }
}
