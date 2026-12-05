import Foundation
import Testing
@testable import Environments

@Suite struct GitRepositoryTests {
    /// A repository with `main` and an `origin` beside it, in a folder of its own.
    private struct Fixture {
        let root: URL
        let folder: String
        let host = LocalHost()
        var repository: GitRepository { GitRepository(root: folder, host: host) }

        init() async throws {
            root = FileManager.default.temporaryDirectory.appending(path: "git-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            folder = root.appending(path: "work").path(percentEncoded: false)
            let origin = root.appending(path: "origin.git").path(percentEncoded: false)
            _ = try await host.run("git init -q --bare -b main \(Shell.quote(origin))", in: root.path(percentEncoded: false), timeout: .seconds(30))
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            _ = try await sh("git init -q -b main && git config user.email t@t && git config user.name t && git config commit.gpgsign false && printf 'one\\ntwo\\nthree\\n' > a.txt && git add -A && git commit -qm init && git remote add origin \(Shell.quote(origin)) && git push -q -u origin main && git remote set-head origin main")
        }

        @discardableResult
        func sh(_ command: String) async throws -> String {
            try await host.run(command, in: folder, timeout: .seconds(30)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func mergedAndGoneBranchesCanGoButNotTheCurrentOrMain() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        // merged: its commit is in main. gone: pushed, then deleted on the remote. open: work not in main.
        try await git.sh("git branch merged && git checkout -q -b gone && git commit -q --allow-empty -m g && git push -q -u origin gone && git push -q origin --delete gone")
        try await git.sh("git checkout -q main && git checkout -q -b open && git commit -q --allow-empty -m o && git checkout -q main")
        try await git.repository.fetch()
        let branches = try await git.repository.branches()
        let base = try await git.repository.defaultBranch()
        #expect(base == "origin/main")
        #expect(branches.first?.name == "main" && branches.first?.isCurrent == true)
        let gone = try #require(branches.first { $0.name == "gone" })
        #expect(gone.upstreamGone && !gone.isMerged && gone.upstream == "origin/gone")
        #expect(branches.first { $0.name == "merged" }?.isMerged == true)
        #expect(branches.contains { $0.isRemote && $0.name == "origin/main" })
        #expect(!branches.contains { $0.name.hasSuffix("/HEAD") })

        let removable = GitRepository.removable(branches, defaultBranch: base).map(\.name).sorted()
        #expect(removable == ["gone", "merged"])
        // `gone` has a commit main hasn't: only a forced delete takes it.
        let failed = await git.repository.deleteBranches(["merged", "gone"], force: false)
        #expect(failed.map(\.name) == ["gone"])
        #expect(await git.repository.deleteBranches(["gone"], force: true).isEmpty)
        #expect(try await git.sh("git branch --format='%(refname:short)' | sort") == "main\nopen")
    }

    @Test func aMergeThatConflictsWaitsAndYoursIsTheCurrentBranch() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nFEATURE\\nthree\\n' > a.txt && git commit -qam f && git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m")
        try await git.repository.merge("feature")
        let state = try await git.repository.state()
        #expect(state.operation == .merge && state.conflicts == ["a.txt"] && state.branch == "main")
        let versions = await git.repository.versions(of: "a.txt", during: .merge)
        #expect(versions.base == "one\ntwo\nthree\n" && versions.yours == "one\nMAIN\nthree\n" && versions.theirs == "one\nFEATURE\nthree\n")
        #expect(versions.working?.contains("<<<<<<<") == true)

        try await git.repository.accept(.theirs, for: ["a.txt"], during: .merge)
        try await git.repository.continueOperation(.merge)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("cat a.txt") == "one\nFEATURE\nthree")
    }

    @Test func inARebaseYoursIsTheCommitBeingReplayed() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("git checkout -q -b feature && printf 'one\\nFEATURE\\nthree\\n' > a.txt && git commit -qam f && git checkout -q main && printf 'one\\nMAIN\\nthree\\n' > a.txt && git commit -qam m && git checkout -q feature")
        // Uncommitted work is put aside and back.
        try await git.sh("printf 'draft\\n' > notes.txt")
        try await git.repository.rebase(onto: "main")
        var state = try await git.repository.state()
        #expect(state.operation == .rebase && state.conflicts == ["a.txt"] && state.branch == "feature")
        #expect(state.step?.done == 1 && state.step?.total == 1 && state.stoppedSubject == "f")
        let versions = await git.repository.versions(of: "a.txt", during: .rebase)
        #expect(versions.yours == "one\nFEATURE\nthree\n" && versions.theirs == "one\nMAIN\nthree\n")

        try await git.repository.resolve("a.txt", with: "one\nMAIN\nFEATURE\nthree\n")
        try await git.repository.continueOperation(.rebase)
        state = try await git.repository.state()
        #expect(state.operation == nil && state.branch == "feature")
        #expect(try await git.sh("git log --format=%s") == "f\nm\ninit")
        #expect(try await git.sh("cat notes.txt") == "draft")

        // Abort brings the branch back as it was.
        try await git.sh("git checkout -q main && printf 'one\\nAGAIN\\nthree\\n' > a.txt && git commit -qam again && git checkout -q feature")
        let before = try await git.sh("git rev-parse HEAD")
        try await git.repository.rebase(onto: "main")
        #expect(try await git.repository.state().operation == .rebase)
        try await git.repository.abort(.rebase)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("git rev-parse HEAD") == before)
    }

    @Test func anInteractiveRebaseRewordsSquashesAndDrops() async throws {
        let git = try await Fixture()
        defer { git.remove() }
        try await git.sh("for n in 1 2 3 4; do printf \"$n\\n\" > f$n.txt; git add f$n.txt; git commit -qm \"c$n\"; done")
        let base = try await git.sh("git rev-parse HEAD~4")
        let commits = try await git.repository.commits(since: base)
        #expect(commits.map(\.subject) == ["c1", "c2", "c3", "c4"])
        let plan = [
            RebaseStep(commit: commits[0], action: .reword, message: "first, reworded"),
            RebaseStep(commit: commits[2]),
            RebaseStep(commit: commits[1], action: .fixup),
            RebaseStep(commit: commits[3], action: .drop),
        ]
        try await git.repository.rebaseInteractively(onto: base, plan: plan)
        #expect(try await git.repository.state().operation == nil)
        #expect(try await git.sh("git log --format=%s \(base)..HEAD") == "c3\nfirst, reworded")
        #expect(try await git.sh("ls f*.txt | tr '\\n' ' '") == "f1.txt f2.txt f3.txt")
    }

    @Test func parsesBranchesAndState() {
        let line = ["refs/heads/feature/x", "*", "origin/feature/x", "ahead 2, behind 1", "abc", "1700000000", "Fix it"].joined(separator: "\0")
        let remoteHead = ["refs/remotes/origin/HEAD", " ", "", "", "abc", "1700000000", "x"].joined(separator: "\0")
        let branches = GitRepository.parseBranches(line + "\n" + remoteHead + "\n")
        #expect(branches.count == 1)
        #expect(branches[0].name == "feature/x" && branches[0].isCurrent && branches[0].ahead == 2 && branches[0].behind == 1 && !branches[0].upstreamGone)

        let state = GitRepository.parseState("branch=\nop=rebase-merge\nstep=3/7\nrebasing=feature\nonto=main\nstopped=Add it\n@@\na.txt\0dir/b.txt\0")
        #expect(state.operation == .rebase && state.branch == "feature" && state.step?.done == 3 && state.step?.total == 7)
        #expect(state.incoming == "main" && state.stoppedSubject == "Add it" && state.conflicts == ["a.txt", "dir/b.txt"])
        #expect(GitRepository.parseState("branch=main\n@@\n") == GitState(branch: "main"))
    }
}

@Suite struct ConflictTextTests {
    let text = "a\n<<<<<<< HEAD\nmine\n||||||| base\norig\n=======\nother\n>>>>>>> feature\nb\n<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> feature\n"

    @Test func splitsBlocksAndSettlesThem() throws {
        let conflict = try #require(ConflictText(text))
        #expect(conflict.blocks == [.init(yours: "mine\n", base: "orig\n", theirs: "other\n"), .init(yours: "x\n", base: nil, theirs: "y\n")])
        #expect(conflict.resolved([0: .theirs, 1: .yoursThenTheirs]) == "a\nother\nb\nx\ny\n")
        #expect(conflict.resolved([0: .custom("both\n")]).hasPrefix("a\nboth\nb\n<<<<<<< Yours\nx\n=======\ny\n>>>>>>> Theirs\n"))
        // In a rebase the markers' first side is what came in.
        #expect(ConflictText(text, rebase: true)?.blocks.first?.yours == "other\n")
        #expect(ConflictText("no conflict\n") == nil)
        #expect(ConflictText("<<<<<<< HEAD\nunfinished\n") == nil)
    }
}
