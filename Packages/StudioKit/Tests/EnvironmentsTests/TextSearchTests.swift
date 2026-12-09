import Foundation
import Testing
@testable import Environments

@Suite struct TextSearchTests {
    @Test func readsBothOutputs() {
        let git = TextSearch.parse("src/a b.swift\u{0}12\u{0}    let x = 1\nREADME.md\u{0}3\u{0}x: y\n", root: "/r")
        #expect(git == [TextMatch(root: "/r", path: "src/a b.swift", line: 12, text: "let x = 1"),
                        TextMatch(root: "/r", path: "README.md", line: 3, text: "x: y")])
        let grep = TextSearch.parse("docs/x.md\u{0}7:a: b\nbroken line\n", root: "/p")
        #expect(grep == [TextMatch(root: "/p", path: "docs/x.md", line: 7, text: "a: b")])
    }

    @Test func showsWhereTheQueryIs() {
        let text = "Foo foo food"
        #expect(TextSearch.ranges(of: "foo", in: text, options: .init()).count == 3)
        #expect(TextSearch.ranges(of: "foo", in: text, options: .init(matchCase: true)).count == 2)
        #expect(TextSearch.ranges(of: "foo", in: text, options: .init(wholeWords: true)).count == 2)
        #expect(TextSearch.ranges(of: "f.o", in: text, options: .init()).isEmpty)
        #expect(TextSearch.ranges(of: "f.o", in: text, options: .init(regularExpression: true)).count == 3)
        #expect(TextSearch.ranges(of: "(", in: text, options: .init(regularExpression: true)).isEmpty)
        let long = String(repeating: "a", count: 200) + "needle" + "b"
        #expect(TextSearch.excerpt(of: "needle", in: long, options: .init(), lead: 10) == "…aaaaaaaaaaneedleb")
        #expect(TextSearch.excerpt(of: "needle", in: "x needle", options: .init()) == "x needle")
    }

    @Test func findsInRepositoriesAndFolders() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "textsearch-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = folder.appending(path: "repo")
        let plain = folder.appending(path: "plain")
        for url in [repository.appending(path: "src"), plain.appending(path: "node_modules")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let host = LocalHost()
        _ = try await host.run("""
            git init -q -b main && printf 'build/\\n' > .gitignore && mkdir build \
            && printf 'needle here\\n' > build/out.txt && printf 'one\\nA Needle\\n' > src/a.swift \
            && printf 'needles\\n' > 'src/b c.go' && printf 'needle\\n' > Makefile && git add .gitignore src/a.swift
            """, in: repository.path(percentEncoded: false), timeout: .seconds(120))
        _ = try await host.run("printf 'x\\nneedle\\n' > z.txt && printf 'needle\\n' > node_modules/y.js", in: plain.path(percentEncoded: false), timeout: .seconds(120))
        let roots = [repository.path(percentEncoded: false), plain.path(percentEncoded: false)]

        let all = await TextSearch.search("needle", in: roots, on: host)
        #expect(Set(all.map { "\($0.file.repository)/\($0.path):\($0.line)" }) == ["repo/src/a.swift:2", "repo/src/b c.go:1", "repo/Makefile:1", "plain/z.txt:2"])

        let exact = await TextSearch.search("needle", options: .init(matchCase: true, wholeWords: true), in: roots, on: host)
        #expect(Set(exact.map(\.path)) == ["Makefile", "z.txt"])

        let swift = await TextSearch.search("needle", options: .init(files: "*.swift, Makefile"), in: roots, on: host)
        #expect(Set(swift.map(\.path)) == ["src/a.swift", "Makefile"])
    }
}
