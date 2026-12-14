import Foundation
import Testing
@testable import Environments

@Suite struct ProjectMapTests {
    @Test func foldersWithCountsAndTheBuildFiles() throws {
        var listing = "@@REPO . abc123\nREADME.md\nMakefile\ngo.mod\n.github/workflows/ci.yml\n"
        for index in 0..<20 { listing += "chat/internal/usecase/f\(index).go\n" }
        for index in 0..<6 { listing += "chat/internal/domain/d\(index).go\n" }
        for index in 0..<4 { listing += "docs/n\(index).md\n" }
        listing += "tiny/one.go\n"
        let map = try #require(ProjectMap.render(listing))
        #expect(map.contains("chat/ 26 (go 26)"))
        #expect(map.contains("    usecase/ 20 (go 20)"))
        #expect(map.contains("docs/ 4 (md 4)"))
        #expect(!map.contains("tiny/"))
        #expect(map.contains("./ README.md, Makefile, go.mod"))
        #expect(map.contains("Build, test and CI: Makefile, go.mod, .github/workflows/ci.yml"))
    }

    @Test func repositoriesUnderTheFolderEachHaveTheirOwn() throws {
        let map = try #require(ProjectMap.render("@@REPO api 1\nsrc/a.go\nsrc/b.go\nsrc/c.go\n@@REPO web 2\npackage.json\n@@REPO empty 3\n"))
        #expect(map.contains("api/ (its own git repository)"))
        #expect(map.contains("web/ (its own git repository)"))
        #expect(!map.contains("empty/"))
        #expect(ProjectMap.render("") == nil)
    }

    @Test func readsARealRepository() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "map-\(UUID().uuidString.prefix(8))").path(percentEncoded: false)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder + "/src", withIntermediateDirectories: true)
        let host = LocalHost()
        _ = try await host.run("git init -q && for i in 1 2 3 4; do echo x > src/f$i.swift; done && echo y > Package.swift && git add -A && git -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -qm init", in: folder, timeout: .seconds(60))
        let map = try #require(await ProjectMap.make(folder: folder, host: host))
        #expect(map.contains("src/ 4 (swift 4)") && map.contains("Package.swift"))
    }
}
