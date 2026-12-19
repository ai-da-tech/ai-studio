import Foundation
import Testing
@testable import Environments

@Suite struct FileIndexTests {
    private let files = [
        IndexedFile(root: "/p/api", path: "Sources/UserController.swift"),
        IndexedFile(root: "/p/api", path: "Sources/Users/UserRepository.swift"),
        IndexedFile(root: "/p/api", path: "README.md"),
        IndexedFile(root: "/p/web", path: "src/user/controller.ts"),
        IndexedFile(root: "/p/web", path: "README.md"),
        IndexedFile(root: "/p/web", path: "src/main.ts"),
    ]

    @Test func shellDiagnosticsAreNotFiles() {
        let output = "/opt/homebrew/shellenv.sh: write error\nfile:src/a.swift\nwarning\nfile:file:b c\n"
        #expect(FileIndex.decodeFiles(output, root: "/repo").map(\.path) == ["src/a.swift", "file:b c"])
    }

    @Test func theNameComesFirst() {
        let found = FileIndex.search("usercon", in: files)
        #expect(found.first == files[0])
        #expect(found.contains(files[3]))
        #expect(!found.contains(files[1]))
    }

    @Test func anExactNameWins() {
        #expect(FileIndex.search("main.ts", in: files).first == files[5])
        #expect(FileIndex.search("readme", in: files).count == 2)
    }

    @Test func wordsEachMatchAndARepositoryNarrows() {
        #expect(FileIndex.search("readme web/", in: files) == [files[4]])
        #expect(FileIndex.search("src user", in: files).contains(files[3]))
        #expect(FileIndex.search("zzz", in: files).isEmpty)
        #expect(FileIndex.search("  ", in: files).isEmpty)
    }

    @Test func readsWhatGitKnowsAndNotWhatItIgnores() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "fileindex-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = folder.appending(path: "repo")
        let plain = folder.appending(path: "plain")
        for url in [repository.appending(path: "src"), plain.appending(path: "node_modules"), plain.appending(path: "docs")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let host = LocalHost()
        _ = try await host.run("""
            git init -q -b main && printf 'build/\\n' > .gitignore && mkdir build && touch build/out.o src/a.swift 'src/b c.swift' \
            && git add .gitignore src/a.swift && touch new.txt
            """, in: repository.path(percentEncoded: false), timeout: .seconds(120))
        _ = try await host.run("touch docs/x.md node_modules/y.js z.txt", in: plain.path(percentEncoded: false), timeout: .seconds(120))

        let found = await FileIndex.files(in: [repository.path(percentEncoded: false), plain.path(percentEncoded: false)], on: host)
        let paths = Set(found.map { "\($0.repository)/\($0.path)" })
        #expect(paths == ["repo/.gitignore", "repo/src/a.swift", "repo/src/b c.swift", "repo/new.txt", "plain/docs/x.md", "plain/z.txt"])
    }
}
