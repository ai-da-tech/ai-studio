import Foundation
import Testing
@testable import Environments

@Suite struct CheckpointsTests {
    @Test func theFilesComeBackAsTheyWereAndTheUsersIndexStays() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "checkpoint-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.path(percentEncoded: false)
        let host = LocalHost()
        func sh(_ command: String) async throws -> String {
            try await host.run(command, in: folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q && git config user.email t@t && git config user.name t && printf 'one\\n' > a.txt && printf 'ignored\\n' > .gitignore && echo 'build/' >> .gitignore && git add -A && git commit -qm init")
        _ = try await sh("printf 'two\\n' > a.txt && printf 'draft\\n' > notes.txt && mkdir -p build && printf 'x' > build/out && git add a.txt")
        let staged = try await sh("git diff --cached --name-only")

        let tree = try #require(await Checkpoints.snapshot(folder, on: host))
        // The agent's turn: a change, a new file, a removed one.
        _ = try await sh("printf 'three\\n' > a.txt && printf 'new\\n' > b.txt && rm notes.txt")
        let changes = try #require(await Checkpoints.changes(since: tree, in: folder, on: host))
        #expect(Set(changes) == ["M\ta.txt", "A\tb.txt", "D\tnotes.txt"])

        try await Checkpoints.restore(tree, in: folder, on: host)
        #expect(try await sh("cat a.txt") == "two")
        #expect(try await sh("cat notes.txt") == "draft")
        #expect(try await sh("ls b.txt 2>/dev/null; true") == "")
        #expect(try await sh("cat build/out") == "x")
        #expect(try await sh("git diff --cached --name-only") == staged)
        #expect(await Checkpoints.changes(since: tree, in: folder, on: host) == [])
        #expect(await Checkpoints.snapshot("/", on: host) == nil)
    }

    @Test func aTasksDiffShowsEveryChangeNewFilesAndCommitsIncluded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "checkpoint-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.path(percentEncoded: false)
        let host = LocalHost()
        func sh(_ command: String) async throws {
            _ = try await host.run(command, in: folder, timeout: .seconds(120))
        }
        try await sh("git init -q && git config user.email t@t && git config user.name t && printf 'one\\n' > a.txt && git add -A && git commit -qm init")
        let tree = try #require(await Checkpoints.snapshot(folder, on: host))
        // @dev changes a file and commits it, then adds one it doesn't commit.
        try await sh("printf 'two\\n' > a.txt && git commit -qam change && printf 'new\\n' > b.txt")

        let diff = try #require(await Checkpoints.diff(since: tree, in: folder, on: host))
        #expect(diff.contains("2 files changed"))
        #expect(diff.contains("-one") && diff.contains("+two"))
        #expect(diff.contains("+++ b/b.txt") && diff.contains("+new"))
        let cut = try #require(await Checkpoints.diff(since: tree, in: folder, on: host, limit: 40))
        #expect(cut.hasSuffix("[the diff goes on; read the files themselves for the rest]"))
        #expect(await Checkpoints.diff(since: tree, in: "/", on: host) == nil)
    }
}

@Test func selectiveCheckpointRejectsNewerEditsAndPreservesIndex() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.path(percentEncoded: false)
    let host = LocalHost()
    func run(_ command: String) async throws -> String {
        let result = try await host.run(command, in: folder, timeout: .seconds(15))
        try #require(result.status == 0)
        return result.output
    }
    _ = try await run("git init -q && printf old > 'a file' && printf original > gone && git add .")
    let before = try #require(await Checkpoints.snapshot(folder, on: host))
    _ = try await run("printf new > 'a file' && rm gone && printf added > ':new' && git add 'a file'")
    let after = try #require(await Checkpoints.snapshot(folder, on: host))
    let paths = try await Checkpoints.paths(from: before, to: after, in: folder, on: host)
    #expect(Set(paths) == ["a file", "gone", ":new"])
    #expect(try await Checkpoints.patch("a file", from: before, to: after, in: folder, on: host).contains("+new"))
    func restore(_ path: String) async throws {
        try await Checkpoints.restoreFile(path, from: before, matching: after, in: folder, on: host)
    }
    _ = try await run("printf later > 'a file'")
    await #expect(throws: CheckpointError.self) { try await restore("a file") }
    await #expect(throws: CheckpointError.self) { try await restore("../outside") }
    try await restore("gone")
    try await restore(":new")
    #expect(try await run("cat 'a file' gone") == "lateroriginal")
    _ = try await run("test ! -e ':new' && printf new > 'a file'")
    try await restore("a file")
    #expect(try await run("cat 'a file' && git show ':a file'") == "oldnew")
}
