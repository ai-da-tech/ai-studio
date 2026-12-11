import AgentKit
import Environments
import Foundation
@testable import LanguageServers
import Testing

/// Find Usages, Go to Implementations and Go to Symbol: the answers parsed, and a live server asked.
struct NavigationTests {
    @Test func readsLocationsAndLinks() {
        let range: JSONValue = .object(["start": .object(["line": .number(3), "character": .number(5)]), "end": .object(["line": .number(3), "character": .number(10)])])
        let location: JSONValue = .object(["uri": .string("file:///tmp/a.go"), "range": range])
        let link: JSONValue = .object(["targetUri": .string("file:///tmp/b.go"), "targetRange": range, "targetSelectionRange": range])
        #expect(LanguageServer.locations(.array([location, link])).map(\.path) == ["/tmp/a.go", "/tmp/b.go"])
        #expect(LanguageServer.locations(location).first?.range.start == LSPPosition(line: 3, character: 5))
        #expect(LanguageServer.locations(.null).isEmpty)
    }

    /// gopls: where `greet` is used, the file's symbols and the project's by name.
    @Test(.timeLimit(.minutes(3)), .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's gopls")) func goFindsUsagesAndSymbols() async throws {
        let folder = try LiveLanguageServerTests.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "package main\n\nimport \"fmt\"\n\nfunc greet() string { return \"hi\" }\n\nfunc main() {\n\tfmt.Println(greet())\n\tfmt.Println(greet())\n}\n"
        try "module probe\n\ngo 1.22\n".write(toFile: folder + "/go.mod", atomically: true, encoding: .utf8)
        let path = folder + "/main.go"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let (spec, languageID) = try #require(LanguageServerSpec.forFile("main.go"))
        let server: LanguageServer
        do {
            server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        } catch where "\(error)".contains("No ") {
            return
        }
        await server.open(path, languageID: languageID, text: text)
        #expect(await server.findsReferences)
        var usages: [LSPLocation] = []
        for _ in 0..<10 {
            usages = (try? await server.references(path, at: LSPPosition(line: 4, character: 6))) ?? []
            if usages.count >= 3 { break }
            try await Task.sleep(for: .seconds(1))
        }
        #expect(usages.map(\.range.start.line).sorted() == [4, 7, 8])
        let symbols = try await server.documentSymbols(path)
        #expect(symbols.map(\.name).contains("greet"))
        #expect(symbols.map(\.name).contains("main"))
        let found = try await server.workspaceSymbols("greet")
        #expect(found.contains { $0.name == "greet" && $0.location.path == path })
        await server.stop()
    }
}
