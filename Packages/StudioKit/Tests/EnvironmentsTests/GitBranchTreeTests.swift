import Foundation
import Testing
@testable import Environments

@Suite struct GitBranchTreeTests {
    private func branch(_ name: String, remote: Bool = false) -> GitBranch {
        GitBranch(name: name, isRemote: remote, isCurrent: false, upstream: nil, ahead: 0, behind: 0, upstreamGone: false,
                  commit: "c", subject: "s", date: .now)
    }

    @Test func localBranchesGoInFoldersBySlash() {
        let tree = GitBranchNode.local([branch("main"), branch("feature/b"), branch("feature/a"), branch("fix/deep/one"),
                                        branch("feature"), branch("origin/main", remote: true)])
        // Folders first, by name; then branches. A name that is a branch and a folder keeps both.
        #expect(tree.map(\.title) == ["feature", "fix", "feature", "main"])
        #expect(tree[0].children?.map(\.title) == ["a", "b"])
        #expect(tree[0].children?.first?.branch?.name == "feature/a")
        #expect(tree[1].children?.first?.title == "deep")
        #expect(tree[1].children?.first?.children?.first?.branch?.name == "fix/deep/one")
        #expect(tree[2].children == nil && tree[2].branch?.name == "feature")
        #expect(Set(tree.map(\.id)).count == tree.count)
        #expect(tree.flatMap(\.branches).count == 5)
    }

    @Test func remoteBranchesGoUnderTheirRemote() {
        let tree = GitBranchNode.remotes([branch("origin/main", remote: true), branch("upstream/dev", remote: true),
                                          branch("origin/feature/x", remote: true), branch("main")])
        #expect(tree.map(\.title) == ["origin", "upstream"])
        #expect(tree[0].children?.map(\.title) == ["feature", "main"])
        #expect(tree[0].children?.first?.children?.first?.branch?.name == "origin/feature/x")
        #expect(tree[0].id != GitBranchNode.local([branch("origin")]).first?.id)
    }

    @Test func tagsNewestFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gittags-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = LocalHost()
        let folder = root.path(percentEncoded: false)
        _ = try await host.run("""
            git init -q -b main && git config commit.gpgsign false && git config tag.gpgsign false \
            && GIT_COMMITTER_DATE=@1700000000 git -c user.name=T -c user.email=t@t commit -q --allow-empty -m one \
            && GIT_COMMITTER_DATE=@1700000000 git -c user.name=T -c user.email=t@t tag -a v1 -m v1 \
            && GIT_COMMITTER_DATE=@1700000100 git -c user.name=T -c user.email=t@t tag -a v2 -m v2
            """, in: folder, timeout: .seconds(120))
        #expect(try await GitRepository(root: folder, host: host).tags() == ["v2", "v1"])
    }
}

@Suite struct GitSummaryTests {
    @Test func readsTheBranchHeaders() {
        let summary = GitRepository.parseSummary("""
            # branch.oid 0123
            # branch.head feat/x
            # branch.upstream origin/feat/x
            # branch.ab +2 -5
            1 .M N... 100644 100644 100644 a b file.txt
            """)
        #expect(summary == GitSummary(branch: "feat/x", ahead: 2, behind: 5, hasUpstream: true))
        #expect(GitRepository.parseSummary("# branch.oid 0123\n# branch.head (detached)\n") == GitSummary())
    }

    @Test func aRealRepository() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "gitsummary-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = LocalHost()
        let folder = root.path(percentEncoded: false)
        _ = try await host.run("git init -q -b trunk && git -c user.name=T -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m one",
                               in: folder, timeout: .seconds(120))
        #expect(try await GitRepository(root: folder, host: host).summary() == GitSummary(branch: "trunk"))
    }
}

@Suite struct BranchSwitchTests {
    private func repository(_ name: String, in folder: URL) async throws -> GitRepository {
        let root = folder.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.path(percentEncoded: false)
        _ = try await LocalHost().run("git init -q -b main && git -c user.name=T -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m one",
                                      in: path, timeout: .seconds(120))
        return GitRepository(root: path, host: LocalHost())
    }

    @Test func aBranchByNameAcrossRepositories() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "branchswitch-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await repository("a", in: folder)
        let second = try await repository("b", in: folder)
        _ = try await LocalHost().run("git branch feat/x", in: first.root, timeout: .seconds(120))
        // A clone of the first has the branch only on its remote.
        _ = try await LocalHost().run("git clone -q \(Shell.quote(first.root)) c", in: folder.path(percentEncoded: false), timeout: .seconds(120))
        let clone = GitRepository(root: folder.appending(path: "c").path(percentEncoded: false), host: LocalHost())

        #expect(try await first.switchBranch(named: "feat/x", creating: false) == .switched)
        #expect(try await first.switchBranch(named: "feat/x", creating: false) == .alreadyOn)
        #expect(try await second.switchBranch(named: "feat/x", creating: false) == .missing)
        #expect(try await second.switchBranch(named: "feat/x", creating: true) == .created)
        #expect(try await clone.switchBranch(named: "feat/x", creating: false) == .switched)
        let tracking = try await LocalHost().run("git rev-parse --abbrev-ref feat/x@{upstream}", in: clone.root, timeout: .seconds(120))
        #expect(tracking.output.trimmingCharacters(in: .whitespacesAndNewlines) == "origin/feat/x")
        #expect(try await second.branchNames().local == ["main", "feat/x"])
    }
}
