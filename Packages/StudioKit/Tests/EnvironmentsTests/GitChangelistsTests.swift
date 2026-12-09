import Foundation
import Testing
@testable import Environments

@Suite struct GitChangelistsTests {
    private func file(_ path: String) -> ChangedFile { ChangedFile(path: path, oldPath: nil, kind: .modified, isStaged: false) }

    @Test func filesGoToTheirListOrTheActiveOne() {
        var lists = GitChangelists()
        lists.move(["b.txt"], to: "Feature")
        lists.add("Later")
        let files = [file("a.txt"), file("b.txt"), file("c.txt")]
        var grouped = lists.grouped(files)
        #expect(grouped.map(\.list) == ["Changes", "Feature", "Later"])
        #expect(grouped.map { $0.files.map(\.path) } == [["a.txt", "c.txt"], ["b.txt"], []])

        lists.activate("Later")
        grouped = lists.grouped(files)
        #expect(grouped.map { $0.files.map(\.path) } == [[], ["b.txt"], ["a.txt", "c.txt"]])
        #expect(lists.list(of: "b.txt") == "Feature" && lists.list(of: "z.txt") == "Later")

        lists.rename("Later", to: "Someday")
        #expect(lists.active == "Someday")
        lists.move(["b.txt"], to: "Someday")
        #expect(lists.lists.first { $0.name == "Feature" }?.paths == [])
        lists.remove("Someday")
        #expect(lists.active == "Changes" && lists.lists.map(\.name) == ["Changes", "Feature"])
        lists.remove("Changes")
        lists.remove("Feature")
        #expect(lists.lists.count == 1)

        lists.move(["x.txt", "y.txt"], to: "Feature")
        lists.prune(keeping: ["y.txt"])
        #expect(lists.lists.first { $0.name == "Feature" }?.paths == ["y.txt"])
    }

    @Test func listsAreKeptInTheGitFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "changelists-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = LocalHost()
        let folder = root.path(percentEncoded: false)
        _ = try await host.run("git init -q -b main", in: folder, timeout: .seconds(120))
        let git = GitRepository(root: folder, host: host)
        #expect(await git.changelists() == GitChangelists())
        var lists = GitChangelists()
        lists.move(["a.txt"], to: "Feature")
        lists.activate("Feature")
        try await git.save(lists)
        #expect(await git.changelists() == lists)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: ".git/ai-studio/changelists.json").path(percentEncoded: false)))
        #expect(try await host.run("git status --porcelain", in: folder, timeout: .seconds(120)).output.isEmpty)
    }
}
