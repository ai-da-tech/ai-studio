import AgentKit
import Environments
import Foundation
@testable import LanguageServers
import Testing

/// Find Usages, Go to Implementations and Go to Symbol: the answers parsed, and a live server asked.
struct NavigationTests {
    @Test func hierarchyUsesSelectionAndDirection() {
        let point: JSONValue = .object(["line": .number(4), "character": .number(2)])
        let range: JSONValue = .object(["start": point, "end": point])
        let item: JSONValue = .object(["name": .string("work"), "uri": .string("file:///tmp/a.swift"), "selectionRange": range])
        let incoming: JSONValue = .array([.object(["from": item]), .null])
        #expect(LanguageServer.relatedItems(incoming, by: .callers).first?.location.range.start.line == 4)
        #expect(LanguageServer.relatedItems(incoming, by: .callees).isEmpty)
        #expect(LanguageServer.relatedItems(.array([.object(["to": item])]), by: .callees).first?.name == "work")
        #expect(LanguageServer.relatedItems(.array([item]), by: .parents).first?.location.path == "/tmp/a.swift")
        #expect(LanguageServer.relatedItems(.null, by: .children).isEmpty)
    }

    @Test func readsLocationsAndLinks() {
        let range: JSONValue = .object(["start": .object(["line": .number(3), "character": .number(5)]), "end": .object(["line": .number(3), "character": .number(10)])])
        let location: JSONValue = .object(["uri": .string("file:///tmp/a.go"), "range": range])
        let link: JSONValue = .object(["targetUri": .string("file:///tmp/b.go"), "targetRange": range, "targetSelectionRange": range])
        #expect(LanguageServer.locations(.array([location, link])).map(\.path) == ["/tmp/a.go", "/tmp/b.go"])
        #expect(LanguageServer.locations(location).first?.range.start == LSPPosition(line: 3, character: 5))
        #expect(LanguageServer.locations(.null).isEmpty)
    }

    @Test(.timeLimit(.minutes(3)), .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Requires SourceKit-LSP"))
    func swiftFindsIndexedUsagesAcrossFiles() async throws {
        let folder = try LiveLanguageServerTests.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let manifest = """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Probe", targets: [.target(name: "Probe")])
        """
        try manifest.write(toFile: folder + "/Package.swift", atomically: true, encoding: .utf8)
        let sources = folder + "/Sources/Probe"
        try FileManager.default.createDirectory(atPath: sources, withIntermediateDirectories: true)
        let path = sources + "/Greeting.swift"
        let text = "func greet() -> String { \"hi\" }\n"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let caller = sources + "/Caller.swift"
        try "func call() { print(greet()) }\n".write(toFile: caller, atomically: true, encoding: .utf8)
        let build = try await LocalHost().run("swift build --enable-index-store", in: folder, timeout: .seconds(90))
        try #require(build.status == 0, "\(build.output.suffix(600))")
        let (spec, languageID) = try #require(LanguageServerSpec.forFile(path))
        let server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        await server.open(path, languageID: languageID, text: text)
        var uses: [LSPLocation] = []
        for _ in 0..<20 {
            uses = try await server.references(path, at: .init(line: 0, character: 6))
            if uses.contains(where: { $0.path == caller }) { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        await server.stop()
        #expect(uses.contains { $0.path == caller && $0.range.start.character == 20 })
    }

    /// gopls: where `greet` is used, the file's symbols and the project's by name.
    @Test(.timeLimit(.minutes(3)), .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's gopls")) func goFindsUsagesAndSymbols() async throws {
        let folder = try LiveLanguageServerTests.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "package main\n\nimport \"fmt\"\n\nfunc greet() string { return \"hi\" }\n\nfunc main() {\n\tfmt.Println(greet())\n\tfmt.Println(greet())\n\tgreet := 42\n\tfmt.Println(greet)\n}\n"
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
        if let roots = try await server.roots(path, at: .init(line: 4, character: 6), relation: .callers) {
            let greet = try #require(roots.first)
            let callers = try await server.related(to: greet, by: .callers)
            #expect(callers.contains { $0.name == "main" })
        }
        let hits = try await server.highlights(path, at: .init(line: 4, character: 6))
        #expect(hits?.map { $0.start.line }.sorted() == [4, 7, 8])
        let local = try await server.highlights(path, at: .init(line: 9, character: 2))
        #expect(local?.map { $0.start.line }.sorted() == [9, 10])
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
