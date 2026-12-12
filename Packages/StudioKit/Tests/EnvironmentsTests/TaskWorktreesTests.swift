import Foundation
import Testing
@testable import Environments

@Suite struct TaskWorktreesTests {
    private func repository() async throws -> (folder: String, host: LocalHost, sh: (String, String?) async throws -> String, root: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "worktrees-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.path(percentEncoded: false)
        let host = LocalHost()
        let sh: (String, String?) async throws -> String = { command, place in
            try await host.run(command, in: place ?? folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q -b main && git config user.email t@t && git config user.name t && printf 'one\\n' > a.txt && git add -A && git commit -qm init", nil)
        return (folder, host, sh, root)
    }

    @Test func twoTasksWorkSideBySideEachOnItsBranch() async throws {
        let (folder, host, sh, root) = try await repository()
        defer { try? FileManager.default.removeItem(at: root) }
        // A change left uncommitted in the main working copy stays there.
        _ = try await sh("printf 'mine\\n' > a.txt", nil)
        let first = UUID(), second = UUID()
        let one = try await TaskWorktrees.make(of: folder, task: first, branch: "ai/one", on: host)
        let two = try await TaskWorktrees.make(of: folder, task: second, branch: "ai/two", on: host)
        #expect(one != two && one.contains("/.git/ai-studio-worktrees/" + TaskWorktrees.name(of: first)))
        #expect(try await sh("cat a.txt", one) == "one", "it starts from HEAD, not the main copy's changes")
        #expect(try await sh("git branch --show-current", one) == "ai/one")
        #expect(try await sh("git branch --show-current", two) == "ai/two")

        _ = try await sh("printf 'two\\n' > a.txt && git commit -qam 'task one'", one)
        _ = try await sh("printf 'new\\n' > b.txt", two)
        #expect(try await sh("cat a.txt", nil) == "mine", "neither task touches the main copy")
        #expect(try await sh("ls b.txt 2>/dev/null; true", nil) == "")
        #expect(try await sh("git status --porcelain", nil) == "M a.txt")

        // Made again: the same folder, as it is.
        #expect(try await TaskWorktrees.make(of: folder, task: first, branch: "ai/one", on: host) == one)
        #expect(try await sh("cat a.txt", one) == "two")
    }

    @Test func aWorktreeGoesOnlyWhenNothingIsLeftInIt() async throws {
        let (folder, host, sh, root) = try await repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let done = UUID(), busy = UUID(), committed = UUID()
        let empty = try await TaskWorktrees.make(of: folder, task: done, branch: "ai/done", on: host)
        let dirty = try await TaskWorktrees.make(of: folder, task: busy, branch: "ai/busy", on: host)
        let kept = try await TaskWorktrees.make(of: folder, task: committed, branch: "ai/kept", on: host)
        _ = try await sh("printf 'draft\\n' > c.txt", dirty)
        _ = try await sh("printf 'x\\n' > a.txt && git commit -qam work", kept)

        #expect(await TaskWorktrees.remove(empty, of: folder, branch: "ai/done", on: host))
        #expect(!FileManager.default.fileExists(atPath: empty))
        #expect(try await sh("git branch --list ai/done", nil) == "", "a branch with nothing of its own goes too")

        #expect(await !TaskWorktrees.remove(dirty, of: folder, branch: "ai/busy", on: host), "uncommitted work is kept")
        #expect(FileManager.default.fileExists(atPath: dirty + "/c.txt"))

        #expect(await TaskWorktrees.remove(kept, of: folder, branch: "ai/kept", on: host))
        #expect(try await sh("git branch --list ai/kept", nil).contains("ai/kept"), "a branch with commits stays")
        // Taken up again from its branch.
        let again = try await TaskWorktrees.make(of: folder, task: committed, branch: "ai/kept", on: host)
        #expect(try await sh("cat a.txt", again) == "x")
    }

    @Test func aRepositoryWithoutACommitSaysSo() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "worktrees-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.path(percentEncoded: false)
        _ = try await LocalHost().run("git init -q", in: folder, timeout: .seconds(30))
        await #expect(throws: HostFailure.self) {
            try await TaskWorktrees.make(of: folder, task: UUID(), branch: "ai/x", on: LocalHost())
        }
    }
}
