import Foundation
import Testing
@testable import Environments
@testable import SourceControl

/// This Mac, slowed where asked and with folders seen elsewhere: one repository's reads end after another's, and two
/// hosts see different repositories at the same path, as a project moved to a sandbox does.
private struct SlowHost: ProjectHost {
    let identity: String
    /// Where a folder really is.
    var places: [String: String] = [:]
    /// How long a command waits before it runs, by its folder and text.
    var delay: @Sendable (_ command: String, _ folder: String) -> Duration = { _, _ in .zero }
    private let base = LocalHost()

    init(_ identity: String, places: [String: String] = [:], delay: @escaping @Sendable (String, String) -> Duration = { _, _ in .zero }) {
        self.identity = identity
        self.places = places
        self.delay = delay
    }

    private func place(_ folder: String) -> String { places[folder] ?? folder }

    func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        try await run(command, in: folder, timeout: timeout, limit: 100_000)
    }

    func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput {
        try await Task.sleep(for: delay(command, folder))
        return try await base.run(command, in: place(folder), timeout: timeout, limit: limit)
    }

    func read(_ path: String) async throws -> Data { try await base.read(path) }
    func write(_ data: Data, to path: String) async throws { try await base.write(data, to: path) }
    func list(_ folder: String) async throws -> [String] { try await base.list(place(folder)) }
    func start(_ script: String, in folder: String) -> RunningCommand { base.start(script, in: place(folder)) }
    func launch(_ command: String, in folder: String) -> ProcessLaunch { base.launch(command, in: place(folder)) }
    func tunnel(to address: String, port: Int) -> ProcessLaunch? { nil }
}

/// A repository in a folder of its own, on `branch`, with a commit made there.
private func repository(_ name: String, branch: String, files: [String: String] = [:]) async throws -> String {
    let folder = FileManager.default.temporaryDirectory.appending(path: "sourcecontrol-\(name)-\(UUID().uuidString.prefix(8))").path(percentEncoded: false)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let setup = "git init -q -b \(branch) && git config user.email t@t && git config user.name t && git config commit.gpgsign false"
        + " && printf 'one\\n' > base.txt && git add -A && git commit -qm 'on \(branch)'"
    _ = try await LocalHost().run(setup, in: folder, timeout: .seconds(60))
    for (path, text) in files {
        try Data(text.utf8).write(to: URL(filePath: folder).appending(path: path))
    }
    return folder
}

private func sh(_ command: String, in folder: String) async throws -> String {
    try await LocalHost().run(command, in: folder, timeout: .seconds(60)).output.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Waits until `condition` holds, for a few seconds at most.
@MainActor
private func eventually(_ seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
    let end = Date.now.addingTimeInterval(seconds)
    while Date.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

@MainActor
@Suite struct SwitchingTests {
    @Test func manualRepositorySurvivesFileRestorationAndProjectReopening() async throws {
        let first = try await repository("first", branch: "main")
        defer { try? FileManager.default.removeItem(atPath: first) }
        let second = try await repository("second", branch: "work")
        defer { try? FileManager.default.removeItem(atPath: second) }
        let id = UUID()
        let git = ProjectGit(projectID: id)
        defer { git.resumeFollowingFiles() }
        git.configure(host: LocalHost(), roots: [first, second])
        git.selectRepository(second)
        git.followFile(first + "/base.txt")
        git.configure(host: LocalHost(), roots: [first, second])
        #expect(git.root == second)
        let reopened = ProjectGit(projectID: id)
        reopened.configure(host: LocalHost(), roots: [first, second])
        reopened.followFile(first)
        #expect(reopened.root == second)
        #expect(await eventually { reopened.state.branch == "work" })
        reopened.resumeFollowingFiles()
        reopened.followFile(first + "/base.txt")
        #expect(reopened.root == first)
        reopened.selectRepository(second)
        reopened.configure(host: LocalHost(), roots: [first])
        #expect(reopened.root == first)
        #expect(reopened.followsFiles)
        #expect(await eventually { reopened.state.branch == "main" })
    }

    @Test func historyFilterReturnsWithItsRepository() async throws {
        let first = try await repository("first", branch: "main")
        defer { try? FileManager.default.removeItem(atPath: first) }
        let second = try await repository("second", branch: "other")
        defer { try? FileManager.default.removeItem(atPath: second) }
        _ = try await sh("git branch topic", in: first)
        let git = ProjectGit()
        git.configure(host: LocalHost(), roots: [first, second])
        git.logScope = .branch("topic")
        git.root = second
        #expect(git.logScope == .all)
        git.logScope = .current
        git.root = first
        git.configure(host: LocalHost(), roots: [second, first])
        #expect(await eventually { git.previewedBranch?.name == "topic" })
        #expect(git.state.branch == "main")
        git.root = second
        #expect(git.logScope == .current)
        #expect(await eventually { git.state.branch == "other" })
    }

    @Test func historyAndCheckoutInLinkedWorktrees() async throws {
        let main = try await repository("history", branch: "feat/messenger-ai-2212")
        let linked = main + "-linked"
        defer {
            try? FileManager.default.removeItem(atPath: linked)
            try? FileManager.default.removeItem(atPath: main)
        }
        _ = try await sh("git worktree add -q -b feat/RD-559 '\(linked)'", in: main)
        let git = ProjectGit()
        git.configure(host: LocalHost(), roots: [main, linked])
        git.logScope = .branch("feat/RD-559")
        #expect(await eventually { git.previewedBranch?.worktree?.hasSuffix("-linked") == true })
        #expect(git.state.branch == "feat/messenger-ai-2212")
        git.root = linked
        #expect(await eventually { git.state.branch == "feat/RD-559" })
        git.logScope = .branch("feat/RD-559")
        #expect(git.previewedBranch == nil)
        let watcher = Task { await git.observeLocalHead() }
        defer { watcher.cancel() }
        try await Task.sleep(for: .milliseconds(500))
        _ = try await sh("git switch -q -c another", in: linked)
        #expect(await eventually {
            git.state.branch == "another" && git.branches.first(where: \.isCurrent)?.name == "another"
                && git.summaries[linked]?.branch == "another"
        })
        #expect(git.previewedBranch?.name == "feat/RD-559")
        #expect(git.previewedBranch?.worktree == nil)
    }

    /// Another repository picked while the last one's read is under way: the last one's branches, state and log never
    /// show over it, then or when its read ends (@architect, 2026-12-15).
    @Test func aRepositoryPickedKeepsTheLastOnesReadOut() async throws {
        let slow = try await repository("slow", branch: "alpha")
        let fast = try await repository("fast", branch: "beta")
        let host = SlowHost("local", delay: { _, folder in folder == slow ? .milliseconds(300) : .zero })
        let git = ProjectGit()
        git.configure(host: host, roots: [slow, fast])
        #expect(git.root == slow)
        // The slow repository's read begun.
        try await Task.sleep(for: .milliseconds(300))
        git.root = fast
        // At once: nothing of the last repository is left to show.
        #expect(git.branches.isEmpty && git.state.branch == nil && git.log.isEmpty)
        #expect(await eventually { git.state.branch == "beta" })
        // The slow read ends meanwhile, its default branch read last: it is dropped.
        try await Task.sleep(for: .seconds(8))
        #expect(git.state.branch == "beta")
        #expect(git.branches.map(\.name) == ["beta"])
        #expect(git.log.map(\.subject) == ["on beta"])
    }

    /// Another branch's log picked while all branches' is read: the branch's log is the one shown.
    @Test func aLogPickedKeepsTheLastOnesReadOut() async throws {
        let folder = try await repository("log", branch: "main")
        _ = try await sh("git checkout -q -b feature && git commit -q --allow-empty -m 'on feature' && git checkout -q main && git commit -q --allow-empty -m 'later on main'", in: folder)
        // All branches' log is slow to come.
        let host = SlowHost("local", delay: { command, _ in command.contains("--branches --remotes") ? .milliseconds(1500) : .zero })
        let git = ProjectGit()
        git.configure(host: host, roots: [folder])
        try await Task.sleep(for: .milliseconds(100))
        git.logScope = .branch("feature")
        #expect(await eventually { git.log.map(\.subject).contains("on feature") })
        try await Task.sleep(for: .milliseconds(2500))
        #expect(git.log.map(\.subject) == ["on feature", "on main"])
        #expect(!git.loadingLog)
    }

    /// The project moved to another host with the same folders: the other host's changes are shown, and the last
    /// host's read, ending later, doesn't come back over them.
    @Test func anotherHostShowsItsOwnChanges() async throws {
        let first = try await repository("first", branch: "main", files: ["first.txt": "x"])
        let second = try await repository("second", branch: "main", files: ["second.txt": "y"])
        let root = "/project"
        let changes = ProjectChanges()
        changes.configure(host: SlowHost("sandbox:a", places: [root: first], delay: { _, _ in .milliseconds(1500) }), roots: [root])
        changes.configure(host: SlowHost("container:b", places: [root: second]), roots: [root])
        #expect(await eventually { changes.repositories.first?.files.map(\.path) == ["second.txt"] })
        try await Task.sleep(for: .seconds(6))
        #expect(changes.repositories.first?.files.map(\.path) == ["second.txt"])
    }

    /// Rolling back a file of one repository leaves the diff of the file of the same name in another shown; a failure
    /// in one repository is told even when another's rollback goes through.
    @Test func rollbacksKeepToTheirRepository() async throws {
        let one = try await repository("one", branch: "main")
        let two = try await repository("two", branch: "main")
        for folder in [one, two] { _ = try await sh("printf 'changed\\n' > base.txt", in: folder) }
        let changes = ProjectChanges()
        changes.configure(host: SlowHost("local"), roots: [one, two])
        #expect(await eventually { changes.count == 2 })
        let changed = try #require(changes.repositories.first?.files.first)
        changes.show(changed, in: one)
        #expect(await eventually { changes.shown?.diff != nil })

        changes.revert(changed, in: two)
        // A file that isn't there fails to roll back in the first repository.
        changes.revert([ChangedFile(path: "missing.txt", oldPath: nil, kind: .modified, isStaged: false)], in: one)
        #expect(await eventually { changes.count == 1 && changes.actionError != nil })
        #expect(changes.shown?.root == one && changes.shown?.file.path == "base.txt")
        #expect(try await sh("cat base.txt", in: two) == "one")
        #expect(try await sh("cat base.txt", in: one) == "changed")
    }

    /// A file's change is found by its full path, in the repository that holds it, so the tree, the tab and the
    /// editor can show its diff; a file with no change has none.
    @Test func steppingRespectsTheFileFilterAndRepository() async throws {
        let one = try await repository("filter-one", branch: "main")
        let two = try await repository("filter-two", branch: "main")
        for root in [one, two] {
            _ = try await sh("touch a-test.swift b.txt c-test.swift", in: root)
        }
        let changes = ProjectChanges()
        changes.configure(host: SlowHost("local"), roots: [one, two])
        #expect(await eventually { changes.count == 6 })
        changes.scope = one
        changes.fileFilter = "TEST swift"
        #expect(changes.position?.count == 2)
        changes.step(1)
        #expect(changes.shown?.file.path == "c-test.swift")
        changes.step(1)
        #expect(changes.shown?.file.path == "a-test.swift")
        changes.fileFilter = "nothing"
        #expect(changes.shown == nil)
        changes.scope = two
        #expect(changes.fileFilter.isEmpty)
        #expect(changes.shown?.root == two)
    }

    @Test func aFilesChangeIsFoundByItsPath() async throws {
        let one = try await repository("find-one", branch: "main")
        let two = try await repository("find-two", branch: "main")
        for folder in [one, two] { _ = try await sh("printf 'changed\\n' > base.txt", in: folder) }
        _ = try await sh("printf 'x' > other.txt", in: two)
        let changes = ProjectChanges()
        changes.configure(host: SlowHost("local"), roots: [one, two])
        #expect(await eventually { changes.count == 3 })
        let found = try #require(changes.change(at: two + "/base.txt"))
        #expect(found.root == two && found.file.path == "base.txt")
        #expect(changes.change(at: one + "/base.txt")?.root == one)
        #expect(changes.change(at: two + "/other.txt")?.file.kind == .untracked)
        #expect(changes.change(at: two + "/missing.txt") == nil)
        #expect(changes.change(at: two + "-extra/base.txt") == nil)
    }

    private struct Refused: LocalizedError { var errorDescription: String? { "refused on the last host" } }

    /// An action begun on the last host that fails after the project moved doesn't put its error on the new host.
    @Test func anActionOfTheLastHostLeavesTheNewOneAlone() async throws {
        let one = try await repository("moved-one", branch: "main")
        let two = try await repository("moved-two", branch: "main")
        let git = ProjectGit()
        git.configure(host: SlowHost("sandbox:a"), roots: [one])
        git.perform("Working…") { _ in
            try await Task.sleep(for: .milliseconds(600))
            throw Refused()
        }
        #expect(git.busy != nil)
        git.configure(host: SlowHost("sandbox:b"), roots: [two])
        try await Task.sleep(for: .seconds(2))
        #expect(git.error == nil)
        #expect(git.busy == nil)
    }

    /// An action that can't start is told, never dropped: no repository, or git busy with another action.
    @Test func anActionThatCantStartIsSaid() async throws {
        let git = ProjectGit()
        git.perform("Pushing…") { _ in }
        #expect(git.error != nil)

        let folder = try await repository("busy", branch: "main")
        git.configure(host: SlowHost("local"), roots: [folder])
        git.perform("First") { _ in try await Task.sleep(for: .milliseconds(500)) }
        git.error = nil
        git.perform("Second") { _ in }
        #expect(git.error != nil)
    }

    /// A stage asked on the last host, queued behind another of its actions, isn't made on the host the project moved to.
    @Test func aQueuedActionOfTheLastHostIsNotMadeOnTheNewOne() async throws {
        let first = try await repository("queued-first", branch: "main", files: ["one.txt": "x"])
        let second = try await repository("queued-second", branch: "main", files: ["one.txt": "y"])
        let root = "/project"
        let changes = ProjectChanges()
        changes.configure(host: SlowHost("sandbox:a", places: [root: first], delay: { command, _ in command.contains("add") ? .milliseconds(800) : .zero }), roots: [root])
        #expect(await eventually { changes.count == 1 })
        let file = try #require(changes.repositories.first?.files.first)
        // Two actions in the repository's queue; the second waits for the first.
        changes.setStaged(true, [file], in: root)
        changes.setStaged(true, [file], in: root)
        changes.configure(host: SlowHost("sandbox:b", places: [root: second]), roots: [root])
        try await Task.sleep(for: .seconds(4))
        #expect(try await sh("git diff --cached --name-only", in: second) == "")
    }
}
