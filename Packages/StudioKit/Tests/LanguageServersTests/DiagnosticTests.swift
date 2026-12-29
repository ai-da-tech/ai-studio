import Foundation
import Environments
@testable import LanguageServers
import Testing

@Test func diagnosticsRespectTheSnapshotAndUTF16LineBounds() throws {
    let revision = UUID()
    var document = DiagnosticDocument(version: 4, revision: revision, text: "🧪я\r\nline\rnext\n")
    func item(_ line: Int, _ column: Int, _ end: Int) -> LSPDiagnostic {
        let range = LSPRange(start: .init(line: line, character: column), end: .init(line: line, character: end))
        return LSPDiagnostic(range: range, severity: .error, message: "test", source: nil)
    }
    #expect(document.report(path: "a", version: 3, items: [item(0, 0, 1)]) == nil)
    #expect(document.report(path: "a", version: 5, items: []) == nil)
    let result = document.report(path: "a", version: 4, items: [
        item(0, 2, 100), item(0, 4, 5), item(0, 4, 4), item(1, -1, 0), item(1, 3, 2), item(2, 0, 4), item(3, 0, 0), item(4, 0, 2)
    ])
    let report = try #require(result)
    #expect(report.revision == revision)
    #expect(report.items == [item(0, 2, 3), item(0, 3, 3), item(2, 0, 4), item(3, 0, 0)])
    #expect(document.report(path: "a", version: nil, items: [])?.items == [])
}

extension LiveLanguageServerTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["swift", "c", "go"])
    func diagnosticClearsAfterCorrection(_ language: String) async throws {
        let probe = try #require(Self.probes[language])
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, text) in probe.files { try text.write(toFile: folder + "/" + name, atomically: true, encoding: .utf8) }
        let path = folder + "/" + probe.file
        let fixed = try #require(["swift": "print(42)\n", "c": "int main(void) { return 0; }\n",
                                  "go": "package main\nfunc main() {}\n"][language])
        try probe.broken.write(toFile: path, atomically: true, encoding: .utf8)
        let (spec, id) = try #require(LanguageServerSpec.forFile(probe.file))
        let server: LanguageServer
        do { server = try await LanguageServer.start(spec, root: folder, on: LocalHost()) }
        catch where error.localizedDescription.contains("No ") || error.localizedDescription.contains("unavailable for the active toolchain") { return }
        let brokenID = UUID(), fixedID = UUID(), reopenedID = UUID()
        await server.open(path, languageID: id, text: probe.broken, revision: brokenID)
        var sawError = false, cleared = false, reopened = false
        for await report in server.diagnostics where report.path == path {
            if report.revision == brokenID, !sawError, report.items.contains(where: { $0.severity == .error }) {
                sawError = true
                await server.change(path, text: fixed, revision: fixedID)
            } else if report.revision == fixedID, !report.items.contains(where: { $0.severity == .error }) {
                guard !cleared else { continue }
                cleared = true
                await server.close(path)
                await server.open(path, languageID: id, text: probe.broken, revision: reopenedID)
            } else if report.revision == reopenedID, report.items.contains(where: { $0.severity == .error }) {
                reopened = true
                break
            }
        }
        await server.close(path)
        await server.stop()
        #expect(sawError && cleared && reopened)
    }
}

extension LiveLanguageServerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_RUFF"] != nil), .timeLimit(.minutes(1)))
    func pythonLintTracksUnsavedImports() async throws {
        let executable = try #require(ProcessInfo.processInfo.environment["STUDIO_RUFF"])
        var spec = try #require(LanguageServerSpec.linters(for: "app.py").first { $0.id == "ruff" })
        spec.launch = "exec " + LanguageServer.quote(executable) + " server"
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/app.py"
        try "[lint]\nselect = [\"F401\"]\n".write(toFile: folder + "/ruff.toml", atomically: true, encoding: .utf8)
        let source = "import os\n"
        try source.write(toFile: path, atomically: true, encoding: .utf8)
        let server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        let before = UUID(), after = UUID()
        await server.open(path, languageID: "python", text: source, revision: before)
        var found = false, fixed = false
        for await report in server.diagnostics where report.path == path {
            if report.revision == before, !found, report.items.contains(where: { $0.code?.stringValue == "F401" }) {
                found = true
                await server.change(path, text: source + "\nprint(os.name)\n", revision: after)
            } else if report.revision == after, report.items.isEmpty {
                fixed = true
                break
            }
        }
        await server.close(path)
        await server.stop()
        #expect(found && fixed)
    }
}

@Test func nestedWebProjectsRespectTheRepositoryBoundary() async throws {
    let base = try LiveLanguageServerTests.folder()
    defer { try? FileManager.default.removeItem(atPath: base) }
    let root = base + "/team's app"
    let nested = root + "/client"
    try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
    for path in [root + "/angular.json", nested + "/tsconfig.json", root + "/eslint.config.js"] {
        try "{}".write(toFile: path, atomically: true, encoding: .utf8)
    }
    let host = LocalHost()
    let roots = try await WebProjectRoots.find(path: nested + "/app.component.ts", repository: root, host: host)
    #expect(roots == ["typescript": nested, "angular": root, "eslint": root])
    let component = try await WebProjectRoots.find(path: nested + "/app.component.tsx", repository: root, host: host)
    #expect(component["angular"] == root && component["typescript"] == nested)
    let react = try await WebProjectRoots.find(path: nested + "/App.tsx", repository: nested, host: host)
    #expect(react == ["typescript": nested])
    try "{}".write(toFile: nested + "/nx.json", atomically: true, encoding: .utf8)
    let nx = try await WebProjectRoots.find(path: nested + "/App.tsx", repository: nested, host: host)
    #expect(nx == react)
    try FileManager.default.removeItem(atPath: nested + "/nx.json")
    let isolated = try await WebProjectRoots.find(path: nested + "/app.html", repository: nested, host: host)
    #expect(isolated.isEmpty)
    let outside = try await WebProjectRoots.find(path: nested + "/app.ts", repository: root + "/cli", host: host)
    #expect(outside.isEmpty)
}

@Test func previewMatchesAppliedText() throws {
    let source = "let a = 1\nprint(a)\n"
    func edit(_ line: Int, _ start: Int, _ end: Int, _ text: String) -> LSPTextEdit {
        LSPTextEdit(range: LSPRange(start: LSPPosition(line: line, character: start), end: LSPPosition(line: line, character: end)), text: text)
    }
    let rename = try #require(WorkspaceChange(path: "a.swift", text: source, edits: [edit(0, 4, 5, "value"), edit(1, 6, 7, "value")]))
    #expect(rename.after == "let value = 1\nprint(value)\n")
    #expect(rename.diff.added == 2 && rename.diff.removed == 2)
    #expect(rename.matches(source))
    #expect(!rename.matches(source + " "))
    #expect(WorkspaceChange(path: "a.swift", text: source, edits: []) == nil)
    let added = try #require(WorkspaceChange(path: "a.swift", text: source, edits: [edit(0, 0, 0, "import Foundation\n")]))
    #expect(added.diff.added == 1 && added.diff.removed == 0)
}
