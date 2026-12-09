import Foundation
import Testing
@testable import Environments

@Suite struct GitLogTests {
    private func entry(_ hash: String, _ parents: String...) -> GitLogEntry {
        GitLogEntry(hash: hash, parents: parents, author: "t", date: .now, subject: hash)
    }

    @Test func aStraightHistoryStaysInOneLane() {
        let rows = GitGraphRow.layout([entry("c", "b"), entry("b", "a"), entry("a")])
        #expect(rows.map(\.column) == [0, 0, 0])
        #expect(Set(rows.map(\.color)).count == 1)
        #expect(rows[0].lines == [.init(half: .bottom, from: 0, to: 0, color: 0)])
        #expect(rows[1].lines.map(\.half) == [.top, .bottom])
        // The root ends its lane: nothing below it.
        #expect(rows[2].lines == [.init(half: .top, from: 0, to: 0, color: 0)])
    }

    @Test func aMergeForksALaneAndTheForkJoinsBack() {
        // m merges f into main: m → (b, f), f → a, b → a.
        let rows = GitGraphRow.layout([entry("m", "b", "f"), entry("f", "a"), entry("b", "a"), entry("a")])
        #expect(rows.map(\.column) == [0, 1, 0, 0])
        // m: its first parent below it, the second in a lane of its own colour.
        #expect(rows[0].lines.contains(.init(half: .bottom, from: 0, to: 1, color: 1)))
        #expect(rows[0].width == 2)
        // f: main's lane passes by it.
        #expect(rows[1].lines.contains(.init(half: .top, from: 0, to: 0, color: 0)))
        #expect(rows[1].lines.contains(.init(half: .bottom, from: 0, to: 0, color: 0)))
        // b runs straight on; f's lane waits beside it for the same parent.
        #expect(rows[2].lines.contains(.init(half: .bottom, from: 1, to: 1, color: 1)))
        // a: both lanes come together in main's.
        #expect(rows[3].lines.filter { $0.half == .top }.allSatisfy { $0.to == rows[3].column })
        #expect(rows[3].lines.filter { $0.half == .bottom }.isEmpty)
    }

    @Test func twoTipsGetTwoLanesThatMeetAtTheirBase() {
        let rows = GitGraphRow.layout([entry("x", "a"), entry("y", "a"), entry("a")])
        #expect(rows.map(\.column) == [0, 1, 0])
        #expect(rows[0].color != rows[1].color)
        #expect(rows[2].lines.contains(.init(half: .top, from: 1, to: 0, color: rows[1].color)))
    }

    @Test func parsesTheLogAndNameStatus() {
        let line = ["abc123", "p1 p2", "Ann", "a@x", "1700000000", "HEAD -> main, origin/main, origin/HEAD, tag: v1", "Merge it"].joined(separator: "\0")
        let entries = GitRepository.parseLog(line + "\n")
        #expect(entries.count == 1)
        #expect(entries[0].parents == ["p1", "p2"] && entries[0].isMerge && entries[0].refs == ["HEAD -> main", "origin/main", "tag: v1"])
        let root = GitRepository.parseLog(["r", "", "Ann", "a@x", "1", "", "Init"].joined(separator: "\0"))
        #expect(root.first?.parents == [] && root.first?.refs == [])

        let files = GitRepository.parseNameStatus("M\0a.txt\0R087\0old.txt\0new.txt\0D\0gone.txt\0A\0dir/n.txt\0")
        #expect(files == [
            GitCommitFile(path: "a.txt", kind: .modified),
            GitCommitFile(path: "new.txt", oldPath: "old.txt", kind: .renamed),
            GitCommitFile(path: "gone.txt", kind: .deleted),
            GitCommitFile(path: "dir/n.txt", kind: .added),
        ])
    }

    @Test func logDetailsAndCommitActionsOnARealRepository() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gitlog-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let folder = root.appending(path: "work").path(percentEncoded: false)
        let origin = root.appending(path: "origin.git").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        @discardableResult func sh(_ command: String) async throws -> String {
            try await host.run(command, in: folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await host.run("git init -q --bare -b main \(Shell.quote(origin))", in: root.path(percentEncoded: false), timeout: .seconds(120))
        try await sh("git init -q -b main && git config user.email t@t && git config user.name t && git config commit.gpgsign false && git remote add origin \(Shell.quote(origin))")
        let repository = GitRepository(root: folder, host: host)
        #expect(try await repository.log().isEmpty)

        try await sh("printf 'one\\n' > a.txt && git add -A && git commit -qm first && git push -q -u origin main")
        try await sh("git checkout -q -b feature && printf 'two\\n' > b.txt && git add -A && git commit -qm second && git mv a.txt c.txt && git commit -qm moved")
        try await sh("git checkout -q main && printf 'one\\nmore\\n' > a.txt && git commit -qam third && git merge -q --no-edit feature")

        let all = try await repository.log()
        #expect(all.first?.isMerge == true && all.last?.subject == "first")
        #expect(all.count == 5 && all.first?.refs.first == "HEAD -> main")
        #expect(GitGraphRow.layout(all).count == 5)
        #expect(try await repository.log(.branch("feature")).map(\.subject) == ["moved", "second", "first"])

        let moved = try #require(all.first { $0.subject == "moved" })
        let details = try await repository.details(of: moved)
        #expect(details.message == "moved" && details.files == [GitCommitFile(path: "c.txt", oldPath: "a.txt", kind: .renamed)])
        let first = try #require(all.last)
        #expect(try await repository.details(of: first).files == [GitCommitFile(path: "a.txt", kind: .added)])
        let third = try #require(all.first { $0.subject == "third" })
        let diff = try await repository.diff(of: GitCommitFile(path: "a.txt", kind: .modified), in: third)
        #expect(diff.added == 1 && diff.removed == 0)
        let firstInHead = await repository.isAncestor(first.hash)
        let headInFirst = await repository.isAncestor(all[0].hash, of: first.hash)
        #expect(firstInHead && !headInFirst)

        // Push: the merge and everything it brought, then nothing.
        var target = try #require(try await repository.pushTarget())
        #expect(target == GitPushTarget(branch: "main", remote: "origin", remoteBranch: "main", tracks: true))
        #expect(try await repository.outgoing(to: target).count == 4)
        try await repository.push(to: target)
        #expect(try await repository.outgoing(to: target).isEmpty)
        // A new branch: its commits on no remote yet; Push sets the upstream.
        try await sh("git checkout -q -b topic && printf 't\\n' > t.txt && git add t.txt && git commit -qm topic")
        target = try #require(try await repository.pushTarget())
        #expect(!target.tracks && target.remoteBranch == "topic")
        #expect(try await repository.outgoing(to: target).map(\.subject) == ["topic"])
        try await repository.push(to: target)
        #expect(try await repository.pushTarget()?.tracks == true)

        // Revert, cherry-pick and reset.
        try await sh("git checkout -q main")
        try await repository.revert(third)
        #expect(try await sh("cat a.txt 2>/dev/null; cat c.txt") == "one")
        let topic = try #require(try await repository.log(.branch("topic")).first)
        try await repository.cherryPick(topic)
        #expect(try await sh("git log -1 --format=%s") == "topic")
        try await repository.reset(to: all[0].hash, mode: .hard)
        #expect(try await sh("git rev-parse HEAD") == all[0].hash)
        try await repository.checkoutRevision(first.hash)
        #expect(try await repository.state().branch == nil)
    }
}
