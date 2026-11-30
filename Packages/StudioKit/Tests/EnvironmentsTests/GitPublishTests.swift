import Foundation
import Testing
@testable import Environments

struct GitPublishTests {
    @Test func branchNamesAreShortReadableAndUnique() {
        let id = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000000")!
        #expect(GitPublish.branchName(taskID: id, title: "Fix the Cancel button!") == "ai/1a2b3c4d-fix-the-cancel-button")
        #expect(GitPublish.branchName(taskID: id, title: "Починить отмену") == "ai/1a2b3c4d")
        #expect(GitPublish.branchName(taskID: id, title: "API: v2 — docs") == "ai/1a2b3c4d-api-v2-docs")
        #expect(GitPublish.branchName(taskID: id, title: String(repeating: "word ", count: 20)).count <= "ai/1a2b3c4d-".count + 40)
    }

    @Test func messagesPutTheTitleFirst() {
        #expect(GitPublish.commitMessage(title: " Fix cancel ", summary: "") == "Fix cancel")
        #expect(GitPublish.commitMessage(title: "Fix cancel", summary: "Stops the group.\n") == "Fix cancel\n\nStops the group.")
    }

    @Test func gitHubRemotesInEveryForm() {
        for remote in ["git@github.com:acme/app.git", "https://github.com/acme/app", "https://github.com/acme/app.git/",
                       "ssh://git@github.com/acme/app.git", "https://x-access-token:abc@github.com/acme/app.git"] {
            #expect(GitPublish.gitHubRepository(fromRemote: remote) == "acme/app", "\(remote)")
        }
        #expect(GitPublish.gitHubRepository(fromRemote: "git@gitlab.com:acme/app.git") == nil)
        #expect(GitPublish.gitHubRepository(fromRemote: "") == nil)
    }

    /// A real repository pushing to a bare one: only the accepted file goes into the commit, on the new branch.
    @Test func commitsTheAcceptedChangesToTheirBranchAndPushes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "publish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let setup = try await host.run("""
            git init -q --bare remote.git && git init -q -b main work && cd work && \
            git config user.email t@example.com && git config user.name T && git remote add origin ../remote.git && \
            printf 'one\\n' > a.txt && printf 'x\\n' > b.txt && git add . && git commit -qm first && git push -q origin main && \
            printf 'two\\n' > a.txt && printf 'y\\n' > b.txt && git add a.txt
            """, in: root.path(percentEncoded: false), timeout: .seconds(30))
        #expect(setup.status == 0, "\(setup.output)")
        let work = root.appending(path: "work").path(percentEncoded: false)

        let before = try await GitPublish.state(of: work, on: host)
        #expect(before.branch == "main" && before.staged == ["a.txt"] && before.gitHubRepository == nil)

        let message = "Fix a\n\nIt's \"quoted\" and $(not run)."
        let steps = StepLog()
        let commit = try await GitPublish.commitAndPush(GitPublish.Plan(branch: "ai/1a2b3c4d-fix-a", message: message), in: work, on: host) { await steps.add($0) }
        #expect(await steps.all == [.branched, .committed, .pushed])

        let check = try await host.run("""
            git -C ../remote.git rev-parse ai/1a2b3c4d-fix-a && git log -1 --format=%B && git show --name-only --format= HEAD && \
            git symbolic-ref --short HEAD && git status --porcelain
            """, in: work, timeout: .seconds(30))
        let lines = check.output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == commit, "the remote has the commit")
        #expect(check.output.contains(message), "the message is kept as written")
        #expect(check.output.contains("a.txt\n") && !check.output.contains("b.txt\nai/"), "only the accepted file is committed")
        #expect(check.output.contains("ai/1a2b3c4d-fix-a\n M b.txt"), "the branch stays checked out with the rest still changed")
    }

    @Test func nothingAcceptedIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "publish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        _ = try await host.run("git init -q && git config user.email t@example.com && git config user.name T && touch a && git add a && git commit -qm first",
                               in: root.path(percentEncoded: false), timeout: .seconds(30))
        await #expect(throws: HostFailure.self) {
            try await GitPublish.commitAndPush(GitPublish.Plan(branch: "ai/x", message: "x"), in: root.path(percentEncoded: false), on: host)
        }
    }
}

private actor StepLog {
    private(set) var all: [GitPublish.Step] = []
    func add(_ step: GitPublish.Step) { all.append(step) }
}
