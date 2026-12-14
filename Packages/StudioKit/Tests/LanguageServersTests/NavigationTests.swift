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

@Suite struct CompletionItemTests {
    @Test func anItemKeepsItsImportItsSnippetAndTheListsDefaults() throws {
        let item: JSONValue = .object([
            "label": .string("•Println"), "insertTextFormat": .number(2), "insertText": .string("Println($1)"), "filterText": .string("Println"),
            "labelDetails": .object(["detail": .string("(a ...any)"), "description": .string("fmt")]), "tags": .array([.number(1)]),
            "additionalTextEdits": .array([.object(["range": .object(["start": .object(["line": .number(2), "character": .number(0)]),
                                                                       "end": .object(["line": .number(2), "character": .number(0)])]),
                                                    "newText": .string("import \"fmt\"\n")])]),
        ])
        let defaults: JSONValue = .object(["editRange": .object(["insert": .object(["start": .object(["line": .number(5), "character": .number(1)]),
                                                                                     "end": .object(["line": .number(5), "character": .number(4)])])]),
                                           "data": .string("kept")])
        let completion = try #require(LanguageServer.completion(item, defaults: defaults))
        #expect(completion.label == "Println" && completion.isSnippet && completion.deprecated)
        #expect(completion.labelDetail == "(a ...any)  fmt" && completion.filterText == "Println")
        #expect(completion.replaces == LSPRange(start: LSPPosition(line: 5, character: 1), end: LSPPosition(line: 5, character: 4)))
        #expect(completion.extraEdits == [LSPTextEdit(range: LSPRange(start: LSPPosition(line: 2, character: 0), end: LSPPosition(line: 2, character: 0)), text: "import \"fmt\"\n")])
        #expect(completion.raw["data"] == .string("kept"))
        // What resolving adds — the import — while the rest of the item stays as the list had it.
        let resolved = try #require(LanguageServer.completion(.object(["label": .string("Println"), "documentation": .string("Prints.")]), defaults: nil, keeping: completion))
        #expect(resolved.documentation == "Prints." && resolved.isSnippet && resolved.replaces == completion.replaces)
    }
}
