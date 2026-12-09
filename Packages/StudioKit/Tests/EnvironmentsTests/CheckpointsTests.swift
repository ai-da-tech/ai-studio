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
}
