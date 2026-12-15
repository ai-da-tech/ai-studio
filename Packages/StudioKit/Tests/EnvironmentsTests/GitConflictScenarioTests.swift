import Foundation
import Testing
@testable import Environments

/// Whole ways through what Git's page does with conflicts, on real repositories: each operation that can stop, each
/// way of settling, and the files that are hard to settle — deleted on one side, binary, large, oddly named.
@Suite struct GitConflictScenarioTests {
    /// A repository with `main` and an `origin` beside it, and a second clone of the origin for someone else's pushes.
    private struct Fixture {
        let root: URL
        let folder: String
        let other: String
        let host = LocalHost()
        var repository: GitRepository { GitRepository(root: folder, host: host) }

        init() async throws {
            root = FileManager.default.temporaryDirectory.appending(path: "gitc-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            folder = root.appending(path: "work").path(percentEncoded: false)
            other = root.appending(path: "other").path(percentEncoded: false)
            let origin = root.appending(path: "origin.git").path(percentEncoded: false)
            let top = root.path(percentEncoded: false)
            _ = try await host.run("git init -q --bare -b main \(Shell.quote(origin))", in: top, timeout: .seconds(120))
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            _ = try await sh("git init -q -b main && \(Self.identity) && printf 'one\\ntwo\\nthree\\n' > a.txt && git add -A && git commit -qm init && git remote add origin \(Shell.quote(origin)) && git push -q -u origin main && git remote set-head origin main")
            _ = try await host.run("git clone -q \(Shell.quote(origin)) other && cd other && \(Self.identity)", in: top, timeout: .seconds(120))
        }

        static let identity = "git config user.email t@t && git config user.name t && git config commit.gpgsign false"

        @discardableResult
        func sh(_ command: String, in place: String? = nil) async throws -> String {
            try await host.run(command, in: place ?? folder, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func entry(_ revision: String) async throws -> GitLogEntry {
            let hash = try await sh("git rev-parse \(revision)")
            let entries = try await repository.log(.all, limit: 100)
            return try #require(entries.first { $0.hash == hash })
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aCherryPickThatConflictsIsSettledAndGoesOn() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nPICKED\\nthree\\n' > a.txt && git commit -qam pick && git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m")
        try await git.repository.cherryPick(try await git.entry("feature"))
        let state = try await git.repository.state()
        #expect(state.operation == .cherryPick && state.conflicts == ["a.txt"])
        try await git.repository.accept(.theirs, for: ["a.txt"], during: .cherryPick)
        try await git.repository.continueOperation(.cherryPick)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("cat a.txt") == "one\nPICKED\nthree")
        #expect(try await git.sh("git log -1 --format=%s") == "pick")
    }

    @Test func aRevertThatConflictsKeepsYoursAndCanBeAborted() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("printf 'one\\nTWO\\nthree\\n' > a.txt && git commit -qam change && printf 'one\\nLATER\\nthree\\n' > a.txt && git commit -qam later")
        try await git.repository.revert(try await git.entry("HEAD~1"))
        #expect(try await git.repository.state().operation == .revert)
        try await git.repository.abort(.revert)
        #expect(try await git.repository.state() == GitState(branch: "main"))
        #expect(try await git.sh("git status --porcelain") == "")

        try await git.repository.revert(try await git.entry("HEAD~1"))
        try await git.repository.accept(.yours, for: ["a.txt"], during: .revert)
        try await git.repository.continueOperation(.revert)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("cat a.txt") == "one\nLATER\nthree")
    }

    /// Settled block by block as the Merge… window does: one block Yours, one Theirs, then saved.
    @Test func aMergeSettledBlockByBlockMakesTheMergeCommit() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        let base = (1...20).map { "line \($0)" }
        func file(_ change: (inout [String]) -> Void) -> String {
            var lines = base
            change(&lines)
            return lines.joined(separator: "\\n") + "\\n"
        }
        try await git.sh("printf '\(file { _ in })' > b.txt && git add b.txt && git commit -qm b")
        try await git.sh("git checkout -q -b feature && printf '\(file { $0[1] = "FEATURE 2"; $0[17] = "FEATURE 18" })' > b.txt && git commit -qam f")
        try await git.sh("git checkout -q main && printf '\(file { $0[1] = "MAIN 2"; $0[17] = "MAIN 18" })' > b.txt && git commit -qam m")
        try await git.repository.merge("feature")
        let versions = await git.repository.versions(of: "b.txt", during: .merge)
        let working = try #require(versions.working)
        let text = try #require(ConflictText(working))
        #expect(text.blocks.count == 2)
        // git wrote no base; merged again with diff3 the blocks get theirs, the working file untouched.
        #expect(text.blocks.allSatisfy { $0.base == nil })
        let withBase = text.withBases(from: await git.repository.mergedWithBase("b.txt").flatMap { ConflictText($0) })
        #expect(withBase.blocks.map(\.base) == ["line 2\n", "line 18\n"])
        #expect(try await git.sh("cat b.txt") + "\n" == working)
        // A block edited by hand since: its blocks are no longer git's, the bases aren't guessed.
        let edited = try #require(ConflictText(working.replacingOccurrences(of: "MAIN 18", with: "MINE 18")))
        #expect(edited.withBases(from: ConflictText(try #require(await git.repository.mergedWithBase("b.txt")))).blocks.allSatisfy { $0.base == nil })
        #expect(ConflictText.text(of: withBase.blocks[0], .theirsThenYours) == "FEATURE 2\nMAIN 2\n")
        try await git.repository.resolve("b.txt", with: text.resolved([0: .yours, 1: .theirs]))
        #expect(try await git.repository.state().conflicts.isEmpty)
        try await git.repository.continueOperation(.merge)
        #expect(try await git.repository.state().operation == nil)
        let merged = try await git.sh("cat b.txt")
        #expect(merged.contains("MAIN 2") && merged.contains("FEATURE 18") && !merged.contains("<<<<<<<"))
        #expect(try await git.sh("git rev-list --parents -n1 HEAD").split(separator: " ").count == 3)
    }

    /// Deleted on one side and changed on the other: Theirs deletes it, Yours keeps it.
    @Test func aFileDeletedOnOneSideIsSettledWhole() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && git rm -q a.txt && git commit -qm gone && git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m")
        try await git.repository.merge("feature")
        #expect(try await git.repository.state().conflicts == ["a.txt"])
        let versions = await git.repository.versions(of: "a.txt", during: .merge)
        #expect(versions.theirs == nil && versions.yours == "one\nMAIN\nthree\n")
        #expect(versions.working.flatMap { ConflictText($0) } == nil)
        try await git.repository.accept(.theirs, for: ["a.txt"], during: .merge)
        try await git.repository.continueOperation(.merge)
        #expect(try await git.repository.state().operation == nil)
        #expect(!FileManager.default.fileExists(atPath: git.folder + "/a.txt"))
    }

    /// Settled by hand in the editor: refused while markers are left, taken once they are gone.
    @Test func aFileSettledByHandIsMarkedOnlyWithoutMarkers() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nFEATURE\\nthree\\n' > a.txt && git commit -qam f && git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m")
        try await git.repository.merge("feature")
        await #expect(throws: (any Error).self) { try await git.repository.markSettled(["a.txt"]) }
        #expect(try await git.repository.state().conflicts == ["a.txt"])
        try await git.sh("printf 'one\\nBOTH\\nthree\\n' > a.txt")
        try await git.repository.markSettled(["a.txt"])
        try await git.repository.continueOperation(.merge)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("git show HEAD:a.txt") == "one\nBOTH\nthree")
    }

    @Test func aBinaryFileInConflictIsSettledWhole() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("printf '\\x00\\x01base' > i.bin && git add i.bin && git commit -qm bin")
        try await git.sh("git checkout -q -b feature && printf '\\x00\\x02feature' > i.bin && git commit -qam f && git checkout -q main && printf '\\x00\\x03main' > i.bin && git commit -qam m")
        try await git.repository.merge("feature")
        #expect(try await git.repository.state().conflicts == ["i.bin"])
        let working = await git.repository.versions(of: "i.bin", during: .merge).working
        #expect(working.flatMap { ConflictText($0) } == nil)
        try await git.repository.accept(.yours, for: ["i.bin"], during: .merge)
        try await git.repository.continueOperation(.merge)
        #expect(try await git.sh("xxd -p i.bin") == "00036d61696e")
    }

    /// Past the 100 KB a command's output is cut to, the versions and the saved file stay whole.
    @Test func aLargeFileInConflictStaysWhole() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("seq 1 40000 > big.txt && git add big.txt && git commit -qm big")
        try await git.sh("git checkout -q -b feature && sed -i '' 's/^20000$/FEATURE/' big.txt && git commit -qam f && git checkout -q main && sed -i '' 's/^20000$/MAIN/' big.txt && git commit -qam m")
        try await git.repository.merge("feature")
        let versions = await git.repository.versions(of: "big.txt", during: .merge)
        #expect(versions.yours?.split(separator: "\n").count == 40000)
        #expect(versions.base?.hasSuffix("39999\n40000\n") == true)
        let working = try #require(versions.working)
        let text = try #require(ConflictText(working))
        try await git.repository.resolve("big.txt", with: text.resolved([0: .theirs]))
        try await git.repository.continueOperation(.merge)
        #expect(try await git.sh("wc -l < big.txt") == "40000")
        #expect(try await git.sh("sed -n 20000p big.txt") == "FEATURE")
    }

    @Test func aFileWithSpacesAndUnicodeInItsNameIsSettled() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        let name = "папка с пробелом/файл (1).txt"
        try await git.sh("mkdir -p 'папка с пробелом' && printf 'base\\n' > \(Shell.quote(name)) && git add -A && git commit -qm n")
        try await git.sh("git checkout -q -b feature && printf 'feature\\n' > \(Shell.quote(name)) && git commit -qam f && git checkout -q main && printf 'main\\n' > \(Shell.quote(name)) && git commit -qam m")
        try await git.repository.merge("feature")
        #expect(try await git.repository.state().conflicts == [name])
        let versions = await git.repository.versions(of: name, during: .merge)
        #expect(versions.theirs == "feature\n")
        try await git.repository.accept(.theirs, for: [name], during: .merge)
        try await git.repository.continueOperation(.merge)
        #expect(try await git.sh("cat \(Shell.quote(name))") == "feature")
    }

    /// A rebase of two commits that both conflict: the first left out, the second settled.
    @Test func aRebaseSkipsOneCommitAndSettlesTheNext() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nF1\\nthree\\n' > a.txt && git commit -qam f1 && printf 'one\\nF2\\nthree\\n' > a.txt && git commit -qam f2")
        try await git.sh("git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m && git checkout -q feature")
        try await git.repository.rebase(onto: "main")
        var state = try await git.repository.state()
        #expect(state.operation == .rebase && state.step?.done == 1 && state.step?.total == 2 && state.stoppedSubject == "f1")
        try await git.repository.skip(.rebase)
        state = try await git.repository.state()
        #expect(state.operation == .rebase && state.stoppedSubject == "f2" && state.conflicts == ["a.txt"])
        try await git.repository.accept(.yours, for: ["a.txt"], during: .rebase)
        try await git.repository.continueOperation(.rebase)
        #expect(try await git.repository.state() == GitState(branch: "feature"))
        #expect(try await git.sh("cat a.txt") == "one\nF2\nthree")
        #expect(try await git.sh("git log --format=%s main..feature") == "f2")
    }

    /// Update over someone else's push that conflicts stops in a rebase; aborted, the branch and the draft are back.
    @Test func anUpdateThatConflictsStopsAndAbortsCleanly() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("printf 'one\\nTHEIRS\\nthree\\n' > a.txt && git commit -qam theirs && git push -q", in: git.other)
        try await git.sh("printf 'one\\nMINE\\nthree\\n' > a.txt && git commit -qam mine && printf 'draft\\n' > notes.txt && git add notes.txt")
        let before = try await git.sh("git rev-parse HEAD")
        try await git.repository.update()
        let state = try await git.repository.state()
        #expect(state.operation == .rebase && state.conflicts == ["a.txt"])
        try await git.repository.abort(.rebase)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("git rev-parse HEAD") == before)
        #expect(try await git.sh("cat notes.txt") == "draft")
    }

    /// Update settled, then pushed: the remote has both commits, nothing is left to push.
    @Test func anUpdateSettledIsPushed() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("printf 'one\\nTHEIRS\\nthree\\n' > a.txt && git commit -qam theirs && git push -q", in: git.other)
        try await git.sh("printf 'one\\nMINE\\nthree\\n' > a.txt && git commit -qam mine")
        try await git.repository.update()
        try await git.repository.accept(.yours, for: ["a.txt"], during: .rebase)
        try await git.repository.continueOperation(.rebase)
        let target = try #require(try await git.repository.pushTarget())
        #expect(try await git.repository.outgoing(to: target).map(\.subject) == ["mine"])
        try await git.repository.push(to: target)
        try await git.repository.fetch()
        #expect(try await git.repository.outgoing(to: target).isEmpty)
        #expect(try await git.sh("git log --format=%s -2 origin/main") == "mine\ntheirs")
    }

    /// Checking a branch out over changes it would overwrite puts them aside and back; where they clash, the files
    /// wait in conflict with no operation and the stash stays.
    @Test func aCheckoutOverClashingChangesLeavesThemToSettle() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nFEATURE\\nthree\\n' > a.txt && git commit -qam f && git checkout -q main && printf 'one\\nDRAFT\\nthree\\n' > a.txt")
        let feature = try #require(try await git.repository.branches().first { $0.name == "feature" })
        try? await git.repository.checkout(feature)
        let state = try await git.repository.state()
        #expect(state.branch == "feature" && state.operation == nil && state.conflicts == ["a.txt"])
        #expect(try await git.sh("git stash list").contains("AI Studio: checkout feature"))
        try await git.repository.accept(.theirs, for: ["a.txt"], during: nil)
        #expect(try await git.repository.state().conflicts.isEmpty)
        #expect(try await git.sh("cat a.txt") == "one\nDRAFT\nthree")
    }
}
