import Foundation
import Testing
@testable import Environments

@Suite struct MacBuildCopyTests {
    /// "The Mac": a repository with one commit and a change of the user's own; "the sandbox": a clone of it, as sbx
    /// makes one, where the agent has committed, changed and added files.
    @Test func theSandboxWorkingCopyIsBuiltFromACopyHereAndTheMacsIsLeftAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mac-build-copy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appending(path: "mac").path(percentEncoded: false)
        let sandbox = root.appending(path: "sandbox").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: mac, withIntermediateDirectories: true)
        let host = LocalHost()
        func sh(_ command: String, _ place: String) async throws -> String {
            try await host.run(command, in: place, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q -b main && git config user.email t@t && git config user.name t && printf '.build/\\n' > .gitignore && printf 'one\\n' > a.txt && git add -A && git commit -qm init", mac)
        _ = try await sh("git clone -q \(Shell.quote(mac)) \(Shell.quote(sandbox)) && git config user.email t@t && git config user.name t", root.path(percentEncoded: false))
        _ = try await sh("printf 'mine\\n' > a.txt", mac)

        _ = try await sh("printf 'two\\n' > a.txt && git commit -qam 'agent' && printf 'three\\n' > a.txt && printf 'new\\n' > b.txt && mkdir .build && touch .build/x", sandbox)
        let status = try await sh("git status --porcelain", sandbox)
        let head = try await sh("git rev-parse HEAD", sandbox)

        let copy = try await MacBuildCopy.sync(sandbox, on: host, into: mac, task: "6F0B1E2A-1111")
        #expect(copy.hasSuffix("/.git/ai-studio-worktrees/build-6f0b1e2a"))
        #expect(try await sh("cat a.txt b.txt", copy) == "three\nnew", "uncommitted and new files come")
        #expect(try await sh("ls .build 2>/dev/null; true", copy) == "", "ignored files don't")

        // Nothing changes in the sandbox's working copy or on the Mac's.
        #expect(try await sh("git status --porcelain", sandbox) == status)
        #expect(try await sh("git rev-parse HEAD", sandbox) == head)
        #expect(try await sh("cat a.txt", mac) == "mine")
        #expect(try await sh("git status --porcelain", mac) == "M a.txt")
        #expect(try await sh("git branch --list", mac) == "* main")

        // Again, unchanged: the same commit, build products in the copy kept. Then a change comes, a removed file goes.
        _ = try await sh("mkdir .build && touch .build/products", copy)
        #expect(try await MacBuildCopy.sync(sandbox, on: host, into: mac, task: "6F0B1E2A-1111") == copy)
        _ = try await sh("rm b.txt && printf 'four\\n' > a.txt", sandbox)
        _ = try await MacBuildCopy.sync(sandbox, on: host, into: mac, task: "6F0B1E2A-1111")
        #expect(try await sh("cat a.txt; ls b.txt 2>/dev/null; ls .build", copy) == "four\nproducts")

        await MacBuildCopy.remove(task: "6F0B1E2A-1111", from: mac)
        #expect(!FileManager.default.fileExists(atPath: copy))
        #expect(try await sh("git for-each-ref refs/ai-studio; git worktree list | wc -l", mac) == "1")
    }

    /// An SSH project's: the Mac has no copy, so AI Studio's own empty repository gets the working copy alone.
    @Test func anEmptyRepositoryHereGetsTheWorkingCopyWithoutItsHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mac-build-copy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "home").path(percentEncoded: false)
        let remote = root.appending(path: "remote").path(percentEncoded: false)
        for folder in [home, remote] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        let host = LocalHost()
        func sh(_ command: String, _ place: String) async throws -> String {
            try await host.run(command, in: place, timeout: .seconds(120)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await sh("git init -q", home)
        _ = try await sh("git init -q -b main && git config user.email t@t && git config user.name t && printf '1\\n' > a.txt && git add -A && git commit -qm one && printf '2\\n' > a.txt && git commit -qam two && printf '3\\n' > a.txt", remote)
        let copy = try await MacBuildCopy.sync(remote, on: host, into: home, task: "ssh")
        #expect(try await sh("cat a.txt", copy) == "3")
        #expect(try await sh("git rev-list --count HEAD", copy) == "1", "the working copy alone")
        _ = try await sh("printf '4\\n' > a.txt", remote)
        _ = try await MacBuildCopy.sync(remote, on: host, into: home, task: "ssh")
        #expect(try await sh("cat a.txt", copy) == "4")
    }

    @Test func aRepositoryWithoutCommitsIsCopiedToo() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mac-build-copy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let mac = root.appending(path: "mac").path(percentEncoded: false)
        let sandbox = root.appending(path: "sandbox").path(percentEncoded: false)
        for folder in [mac, sandbox] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        let host = LocalHost()
        _ = try await host.run("git init -q -b main", in: mac, timeout: .seconds(60))
        _ = try await host.run("git init -q -b main && printf 'x\\n' > Package.swift", in: sandbox, timeout: .seconds(60))
        let copy = try await MacBuildCopy.sync(sandbox, on: host, into: mac, task: "task")
        #expect(try await host.run("cat Package.swift", in: copy, timeout: .seconds(60)).output.trimmingCharacters(in: .whitespacesAndNewlines) == "x")
    }
}

/// Against a real Docker Sandbox made with `--clone` from a repository on this Mac:
/// `STUDIO_SBX_MACBUILD=<sandbox>|<repository on the Mac>`. A commit, a change and a new file made inside reach the
/// copy here; the Mac's own working copy stays as it was.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SBX_MACBUILD"] != nil), .timeLimit(.minutes(10)))
func aRealSandboxWorkingCopyComesToTheMac() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_SBX_MACBUILD"]!.split(separator: "|").map(String.init)
    let sandbox = SandboxHost(name: parts[0]), mac = parts[1], here = LocalHost()
    func sh(_ host: any ProjectHost, _ command: String, _ place: String) async throws -> String {
        try await host.run(command, in: place, timeout: .seconds(300)).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let status = try await sh(here, "git status --porcelain", mac)
    _ = try await sh(sandbox, "git config user.email t@t && git config user.name t && printf '\\n// committed in the sandbox\\n' >> README.md && git commit -qam sandbox && printf 'made in the sandbox\\n' > SANDBOX.txt && printf '\\n// uncommitted\\n' >> README.md", mac)
    let copy = try await MacBuildCopy.sync(mac, on: sandbox, into: mac, task: "live-sbx")
    #expect(try await sh(here, "cat SANDBOX.txt; tail -1 README.md", copy) == "made in the sandbox\n// uncommitted")
    #expect(try await sh(here, "git log -1 --format=%s HEAD~1", copy) == "sandbox")
    #expect(try await sh(here, "git status --porcelain", mac) == status)
    #expect(try await sh(here, "ls SANDBOX.txt 2>/dev/null; true", mac) == "")
}
