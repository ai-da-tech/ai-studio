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
            """, in: root.path(percentEncoded: false), timeout: .seconds(120))
        #expect(setup.status == 0, "\(setup.output)")
        let work = root.appending(path: "work").path(percentEncoded: false)

        let before = try await GitPublish.state(of: work, on: host)
        #expect(before.branch == "main" && before.staged == ["a.txt"] && before.gitHubRepository == nil)

        let message = "Fix a\n\nIt's \"quoted\" and $(not run)."
        let steps = StepLog()
        let commit = try await GitPublish.commitAndPush(GitPublish.Plan(branch: "ai/1a2b3c4d-fix-a", message: message), in: work, on: host) { await steps.add($0) }
        #expect(await steps.all == [.branched, .committed, .pushed])

        let after = try await GitPublish.state(of: work, on: host)
        func resumes(_ current: GitPublish.State) -> Bool {
            GitPublish.canResume(current, preview: before, branch: "ai/1a2b3c4d-fix-a", commit: commit)
        }
        #expect(resumes(after))
        #expect(!resumes(before))
        var moved = after
        moved.revision = "other"
        #expect(!resumes(moved))
        moved = after
        moved.destination = "other"
        #expect(!resumes(moved))
        var restaged = before
        restaged.indexFingerprint = "other"
        #expect(!GitPublish.canResume(restaged, preview: before, branch: "topic", commit: nil))

        let check = try await host.run("""
            git -C ../remote.git rev-parse ai/1a2b3c4d-fix-a && git log -1 --format=%B && git show --name-only --format= HEAD && \
            git symbolic-ref --short HEAD && git status --porcelain
            """, in: work, timeout: .seconds(120))
        let lines = check.output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == commit, "the remote has the commit")
        #expect(check.output.contains(message), "the message is kept as written")
        #expect(check.output.contains("a.txt\n") && !check.output.contains("b.txt\nai/"), "only the accepted file is committed")
        #expect(check.output.contains("ai/1a2b3c4d-fix-a\n M b.txt"), "the branch stays checked out with the rest still changed")
    }

    /// A sandbox's clone stood in for by a plain clone: its branch comes home through the `sandbox-…` remote,
    /// and the Mac's working copy and branch stay as they were.
    @Test func aSandboxsBranchIsFetchedWithoutTouchingTheWorkingCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "fetch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let setup = try await host.run("""
            git init -q -b main mac && cd mac && git config user.email t@example.com && git config user.name T && \
            printf 'one\\n' > a.txt && git commit -qam first 2>/dev/null || (git add a.txt && git commit -qm first) && cd .. && \
            git clone -q mac box && cd box && git config user.email t@example.com && git config user.name T && \
            printf 'two\\n' > a.txt && git add a.txt && cd ../mac && git remote add sandbox-test ../box && printf 'local\\n' > b.txt
            """, in: root.path(percentEncoded: false), timeout: .seconds(120))
        #expect(setup.status == 0, "\(setup.output)")
        let box = root.appending(path: "box").path(percentEncoded: false)
        let mac = root.appending(path: "mac").path(percentEncoded: false)

        let commit = try await GitPublish.commit(GitPublish.Plan(branch: "ai/abc-fix", message: "Fix"), in: box, on: host)
        try await GitPublish.fetch("ai/abc-fix", fromRemote: "sandbox-test", in: mac, on: host)

        let check = try await host.run("git rev-parse ai/abc-fix && git symbolic-ref --short HEAD && git status --porcelain", in: mac, timeout: .seconds(120))
        #expect(check.output == "\(commit)\nmain\n?? b.txt\n")
    }

    @Test func nothingAcceptedIsRefused() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "publish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        _ = try await host.run("git init -q && git config user.email t@example.com && git config user.name T && touch a && git add a && git commit -qm first",
                               in: root.path(percentEncoded: false), timeout: .seconds(120))
        await #expect(throws: HostFailure.self) {
            try await GitPublish.commitAndPush(GitPublish.Plan(branch: "ai/x", message: "x"), in: root.path(percentEncoded: false), on: host)
        }
    }
}

private actor StepLog {
    private(set) var all: [GitPublish.Step] = []
    func add(_ step: GitPublish.Step) { all.append(step) }
}

/// A real Docker Sandbox made with `sbx create --clone`, its change accepted inside: committed there, brought to
/// the Mac through the `sandbox-<name>` remote, pushed from the Mac. `STUDIO_SBX_LIVE=<sandbox>|<repository on the Mac>`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SBX_LIVE"] != nil))
struct LiveSandboxPublishTests {
    @Test func publishesFromARealSandbox() async throws {
        let parts = ProcessInfo.processInfo.environment["STUDIO_SBX_LIVE"]!.split(separator: "|").map(String.init)
        let (name, folder) = (parts[0], parts[1])
        let sandbox = SandboxHost(name: name)
        let mac = LocalHost()
        let state = try await GitPublish.state(of: folder, on: sandbox)
        #expect(!state.staged.isEmpty, "accept a change in the sandbox first")
        let commit = try await GitPublish.commit(GitPublish.Plan(branch: "ai/live-sandbox-check", message: "Check publishing from a sandbox"), in: folder, on: sandbox)
        try await GitPublish.fetch("ai/live-sandbox-check", fromRemote: "sandbox-\(name)", in: folder, on: mac)
        try await GitPublish.push("ai/live-sandbox-check", in: folder, on: mac)
        let pushed = try await mac.run("git ls-remote origin refs/heads/ai/live-sandbox-check", in: folder, timeout: .seconds(120))
        #expect(pushed.output.hasPrefix(commit))
        print("sandbox commit \(commit) pushed from the Mac")
    }
}

struct GitLabRemoteTests {
    @Test func gitLabProjectsInEveryForm() {
        let cases = [
            "https://gitlab.lime-shine.com/base/lime/lime-shine/shine": ("gitlab.lime-shine.com", "base/lime/lime-shine/shine"),
            "git@gitlab.com:acme/app.git": ("gitlab.com", "acme/app"),
            "ssh://git@gitlab.acme.com:2222/group/sub/app.git": ("gitlab.acme.com", "group/sub/app"),
            "https://user:token@gitlab.acme.com/group/app.git/": ("gitlab.acme.com", "group/app"),
        ]
        for (remote, (host, path)) in cases {
            let project = GitPublish.gitLabProject(fromRemote: remote)
            #expect(project?.host == host && project?.path == path, "\(remote)")
            #expect(project?.server.absoluteString == "https://\(host)")
        }
        #expect(GitPublish.gitLabProject(fromRemote: "git@github.com:acme/app.git") == nil, "GitHub is GitHub")
        #expect(GitPublish.gitLabProject(fromRemote: "/local/path/repo") == nil)
    }
}

extension GitPublishTests {
    @Test func retryPushAfterRemoteReturnsUsesTheSameCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let folder = root.path(percentEncoded: false)
        let setup = try await host.run("""
            git init -q -b main && git config user.email t@example.com && git config user.name T &&
            git remote add origin ./offline.git && git commit -qm base --allow-empty &&
            echo first > file && git add file
            """, in: folder, timeout: .seconds(30))
        try #require(setup.status == 0)
        let preview = try await GitPublish.state(of: folder, on: host)
        let plan = GitPublish.Plan(branch: "topic", message: "one change")
        let commit = try await GitPublish.commit(plan, in: folder, on: host)
        await #expect(throws: HostFailure.self) {
            try await GitPublish.push(plan.branch, in: folder, on: host)
        }
        let restored = try await host.run("git init -q --bare offline.git && echo second > file && git add file",
                                          in: folder, timeout: .seconds(30))
        try #require(restored.status == 0)
        let current = try await GitPublish.state(of: folder, on: host)
        try #require(GitPublish.canResume(current, preview: preview, branch: plan.branch, commit: commit))
        try await GitPublish.push(plan.branch, in: folder, on: host)
        let remote = try await host.run("git -C offline.git rev-parse topic", in: folder, timeout: .seconds(30))
        #expect(remote.output.trimmingCharacters(in: .whitespacesAndNewlines) == commit)
        #expect(current.staged == ["file"])
    }
}
