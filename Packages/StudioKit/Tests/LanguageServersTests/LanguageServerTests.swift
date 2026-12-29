import AgentKit
import Environments
import Foundation
@testable import LanguageServers
import Testing

@Test func dartDependencyFramesReuseTheProjectAnalyzer() {
    for path in ["/home/me/.pub-cache/hosted/pub.dev/pkg/lib/src/file.dart",
                 "/opt/flutter/packages/flutter/lib/src/widgets.dart", "/opt/dart-sdk/lib/core/list.dart"] {
        #expect(DartAnalysisRoot.isDependency(path))
    }
    #expect(DartAnalysisRoot.isDependency("/custom/cache/pkg/lib/io.dart", cache: "/custom/cache"))
    #expect(!DartAnalysisRoot.isDependency("/custom/cache2/lib/app.dart", cache: "/custom/cache"))
    #expect(!DartAnalysisRoot.isDependency("/app/lib/main.dart"))
    #expect(DartAnalysisRoot.owner(active: ["/app"], packages: []) == "/app")
    #expect(DartAnalysisRoot.owner(active: [], packages: ["/app"]) == "/app")
    #expect(DartAnalysisRoot.owner(active: [], packages: []) == nil)
    #expect(DartAnalysisRoot.owner(active: ["/a", "/b"], packages: []) == nil)
}

@Suite struct LSPFramerTests {
    @Test func messagesAcrossReadsAndNoiseBefore() throws {
        var framer = LSPFramer()
        let body = #"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#
        let whole = "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        #expect(framer.append(Data("starting up\r\n\r\n".utf8)).isEmpty)
        let half = whole.utf8.count / 2
        #expect(framer.append(Data(whole.utf8.prefix(half))).isEmpty)
        let messages = framer.append(Data(whole.utf8.dropFirst(half)))
        #expect(messages.first?["result"]?["ok"] == .bool(true))
    }

    @Test func serversByFile() {
        #expect(LanguageServerSpec.forFile("main.go")?.spec.id == "go")
        #expect(LanguageServerSpec.forFile("App.tsx")?.languageID == "typescriptreact")
        #expect(LanguageServerSpec.forFile("lib.rs")?.spec.id == "rust")
        for (file, id) in [("app.py", "python"), ("app.js", "typescript"), ("App.java", "java"),
                           ("App.kt", "kotlin"), ("Program.cs", "csharp"), ("App.vue", "vue"), ("app.html", "angular")] {
            #expect(LanguageServerSpec.forFile(file)?.spec.id == id)
        }
        #expect(LanguageServerSpec.forFile("notes.md") == nil)
    }

    @Test func vueAndAngularStandBesideTypeScript() {
        #expect(LanguageServerSpec.forFile("App.vue")?.spec.id == "vue")
        #expect(LanguageServerSpec.companions(for: "App.vue").map(\.id) == ["typescript"])
        #expect(LanguageServerSpec.forFile("app.component.ts")?.spec.id == "typescript")
        #expect(LanguageServerSpec.companions(for: "app.component.ts").map(\.id) == ["angular"])
        // An .html file is Angular's alone, and only inside an Angular workspace.
        let html = LanguageServerSpec.forFile("app.component.html")
        #expect(html?.spec.id == "angular" && html?.spec.needsRoot == true)
        #expect(LanguageServerSpec.forFile("App.tsx")?.spec.id == "typescript")
        #expect(LanguageServerSpec.companions(for: "App.tsx").map(\.id) == ["angular"])
    }
}

/// Real language servers on this Mac, where they are installed.
@Suite(.serialized, .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's toolchains and speech models")) struct LiveLanguageServerTests {
    struct Probe {
        let files: [String: String]
        let file: String
        /// Text with an error in it, for diagnostics.
        let broken: String
        /// Where completion is asked (0-based line and column) and a label it should offer.
        let complete: (LSPPosition, String)
        /// A use of a function, and the line (0-based) where it is declared.
        let definition: (LSPPosition, Int)
        let setup: String?
    }

    private static let baseProbes: [String: Probe] = [
        "go": Probe(files: ["go.mod": "module probe\n\ngo 1.22\n"], file: "main.go",
                    broken: "package main\n\nimport \"fmt\"\n\nfunc greet() string { return \"hi\" }\n\nfunc main() {\n\tfmt.Println(greet())\n\tvar count int = \"x\"\n\tfmt.\n}\n",
                    complete: (LSPPosition(line: 9, character: 5), "Println"), definition: (LSPPosition(line: 7, character: 14), 4), setup: nil),
        "c": Probe(files: [:], file: "main.c",
                   broken: "#include <stdio.h>\n\nstatic int greet(void) { return 1; }\n\nint main(void) {\n    printf(\"%d\", greet());\n    int count = undeclared;\n    pri\n    return 0;\n}\n",
                   complete: (LSPPosition(line: 7, character: 7), "printf"), definition: (LSPPosition(line: 5, character: 20), 2), setup: nil),
        "dart": Probe(files: ["pubspec.yaml": "name: probe\nenvironment:\n  sdk: ^3.0.0\n"], file: "bin/main.dart",
                      broken: "String greet() => 'hi';\n\nvoid main() {\n  print(greet());\n  int count = 'x';\n  final text = 'a';\n  text.\n}\n",
                      complete: (LSPPosition(line: 6, character: 7), "length"), definition: (LSPPosition(line: 3, character: 9), 0), setup: "dart pub get >/dev/null 2>&1"),
        "rust": Probe(files: [:], file: "src/main.rs",
                      broken: "fn greet() -> String { String::from(\"hi\") }\n\nfn main() {\n    println!(\"{}\", greet());\n    let count: i32 = \"x\";\n    let text = String::new();\n    text.\n}\n",
                      complete: (LSPPosition(line: 6, character: 9), "len"), definition: (LSPPosition(line: 3, character: 20), 0),
                      setup: "cargo init --quiet --name probe . 2>/dev/null; true"),
        "python": Probe(files: [:], file: "app.py",
                        broken: "def greet() -> str:\n    return 'hi'\n\nprint(greet())\ncount: int = 'x'\ntext = 'a'\ntext.\n",
                        complete: (LSPPosition(line: 6, character: 5), "upper"), definition: (LSPPosition(line: 3, character: 7), 0), setup: nil),
        "typescript": Probe(files: [:], file: "app.ts",
                            broken: "function greet(): string { return 'hi'; }\n\nconsole.log(greet());\nconst count: number = 'x';\nconst text = 'a';\ntext.\n",
                            complete: (LSPPosition(line: 5, character: 5), "length"), definition: (LSPPosition(line: 2, character: 13), 0), setup: nil),
        "csharp": Probe(files: [:], file: "Program.cs",
                        broken: "static string Greet() => \"hi\";\n\nConsole.WriteLine(Greet());\nint count = \"x\";\nvar text = \"a\";\ntext.\n",
                        complete: (LSPPosition(line: 5, character: 5), "Length"), definition: (LSPPosition(line: 2, character: 19), 0),
                        setup: "dotnet new console -n Probe -o . --force >/dev/null 2>&1 && rm -f Program.cs"),
        "java": Probe(files: [:], file: "App.java",
                      broken: "public class App {\n    static String greet() { return \"hi\"; }\n\n    public static void main(String[] args) {\n        System.out.println(greet());\n        int count = \"x\";\n        String text = \"a\";\n        text.\n    }\n}\n",
                      complete: (LSPPosition(line: 7, character: 13), "length"), definition: (LSPPosition(line: 4, character: 28), 1), setup: nil),
        // A Gradle project: Kotlin's server imports only those and Maven's.
        "kotlin": Probe(files: ["settings.gradle.kts": "rootProject.name = \"probe\"\n",
                                "build.gradle.kts": "plugins {\n    kotlin(\"jvm\") version \"2.3.0\"\n}\nrepositories { mavenCentral() }\n"],
                        file: "src/main/kotlin/App.kt",
                        broken: "fun greet(): String = \"hi\"\n\nfun main() {\n    println(greet())\n    val count: Int = \"x\"\n    val text = \"a\"\n    text.\n}\n",
                        complete: (LSPPosition(line: 6, character: 9), "length"), definition: (LSPPosition(line: 3, character: 12), 0),
                        setup: "mkdir -p src/main/kotlin"),
        "swift": Probe(files: [:], file: "main.swift",
                       broken: "func greet() -> String { \"hi\" }\n\nprint(greet())\nlet count: Int = \"x\"\nlet text = \"a\"\ntext.\n",
                       complete: (LSPPosition(line: 5, character: 5), "count"), definition: (LSPPosition(line: 2, character: 7), 0), setup: nil),
    ]

    static let probes: [String: Probe] = {
        var probes = baseProbes
        if let c = probes["c"] {
            for (id, file) in [("cpp", "main.cpp"), ("objective-c", "main.m"), ("objective-cpp", "main.mm")] {
                probes[id] = Probe(files: [:], file: file, broken: c.broken, complete: c.complete, definition: c.definition, setup: nil)
            }
        }
        probes["javascript"] = Probe(files: ["jsconfig.json": "{\"compilerOptions\":{\"checkJs\":true}}"], file: "app.js",
            broken: "function greet() { return 'hi'; }\n\nconsole.log(greet());\nconst count = unknownName;\nconst text = 'a';\ntext.\n",
            complete: (LSPPosition(line: 5, character: 5), "length"), definition: (LSPPosition(line: 2, character: 13), 0), setup: nil)
        return probes
    }()

    static func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "lsp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return String(cString: realpath(url.path(percentEncoded: false), nil))
    }

    static let requested = ProcessInfo.processInfo.environment["STUDIO_LSP_LANGUAGES"]?.components(separatedBy: ",")
    static let defaults = ["go", "c", "cpp", "objective-c", "objective-cpp", "dart", "rust", "swift"]
        + (ProcessInfo.processInfo.environment["STUDIO_WEB_LIVE"] != nil ? ["python", "typescript", "javascript"] : [])
        + (ProcessInfo.processInfo.environment["STUDIO_JAVA_LIVE"] != nil ? ["java"] : [])

    @Test(.timeLimit(.minutes(5)), arguments: requested ?? defaults)
    func diagnosticsCompletionAndDefinitions(_ language: String) async throws {
        let probe = try #require(Self.probes[language])
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, text) in probe.files { try text.write(toFile: folder + "/" + name, atomically: true, encoding: .utf8) }
        if let setup = probe.setup {
            let ran = try await LocalHost().run(setup, in: folder, timeout: .seconds(300))
            #expect(ran.status == 0, "\(ran.output)")
        }
        let path = folder + "/" + probe.file
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try probe.broken.write(toFile: path, atomically: true, encoding: .utf8)
        let (baseSpec, languageID) = try #require(LanguageServerSpec.forFile(probe.file))
        var spec = baseSpec
        let web = ["typescript", "javascript", "python"].contains(language)
        let environment = ProcessInfo.processInfo.environment
        if let bin = environment["STUDIO_LSP_BIN"] ?? (web ? environment["STUDIO_WEB_LSP_BIN"] : nil) {
            let quoted = bin.replacingOccurrences(of: "'", with: "'\\''")
            spec.launch = "export PATH='\(quoted)':$PATH; " + spec.launchScript
        }
        let server: LanguageServer
        do {
            server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        } catch where "\(error)".contains("unavailable for the active toolchain") || "\(error)".contains("No ") {
            if Self.requested != nil || (ProcessInfo.processInfo.environment["STUDIO_WEB_LIVE"] != nil && ["go", "swift", "python", "typescript", "javascript"].contains(language)) { throw error }
            // Not installed here (rustup's rust-analyzer without the component): nothing to check.
            return
        }
        let errors = Task {
            for await published in server.diagnostics where published.path == path && published.items.contains(where: { $0.severity == .error }) {
                return published.items
            }
            return []
        }
        await server.open(path, languageID: languageID, text: probe.broken)
        let found = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await errors.value } onCancel: { errors.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(90)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        #expect(!found.isEmpty, "\(language): no error diagnostics")

        // Servers index a moment before they answer well; completion is asked a few times.
        var labels: [String] = []
        for _ in 0..<10 {
            labels = (try? await server.completion(path, at: probe.complete.0))?.map(\.label) ?? []
            if labels.contains(where: { $0.hasPrefix(probe.complete.1) }) { break }
            try await Task.sleep(for: .seconds(2))
        }
        #expect(labels.contains { $0.hasPrefix(probe.complete.1) }, "\(language): \(labels.prefix(20))")
        let targets = try await server.definition(path, at: probe.definition.0)
        #expect(targets.first?.range.start.line == probe.definition.1, "\(language): \(targets)")
        // SourceKit-LSP needs a project index for references. The Swift probe is a standalone file.
        if language != "swift", await server.findsReferences {
            let uses = try await server.references(path, at: probe.definition.0)
            #expect(uses.contains { $0.range.start.line == probe.definition.0.line && $0.path == path }, "\(language): missing call site")
        }
        if let hits = try await server.highlights(path, at: probe.definition.0) {
            #expect(hits.contains { $0.start.line == probe.definition.0.line }, "\(language): missing highlight")
        }
        await server.stop()
    }

    @Test func aMissingServerSaysSo() async throws {
        let spec = LanguageServerSpec(id: "none", title: "Nothing", languages: [:], roots: [], commands: ["ai-studio-no-such-server"], install: nil)
        do {
            _ = try await LanguageServer.start(spec, root: "/tmp", on: LocalHost())
            Issue.record("started")
        } catch {
            #expect(error.localizedDescription.contains("No Nothing language server"), "\(error)")
        }
    }
}

/// The same, inside a sandbox made with AI Studio's kits, when `STUDIO_LSP_SANDBOX` names it.
@Suite(.serialized) struct LiveSandboxLanguageServerTests {
    /// Keep the broken file on disk. Only a report for the corrected in-memory revision counts.
    private func clearsAfterEdit(_ server: LanguageServer, path: String, text: String) async -> Bool {
        let revision = UUID()
        await server.change(path, text: text, revision: revision)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await report in server.diagnostics where report.path == path && report.revision == revision {
                    if !report.items.contains(where: { $0.severity == .error }) { return true }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(30)); return false }
            let cleared = await group.next() ?? false
            group.cancelAll()
            return cleared
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"] != nil), .timeLimit(.minutes(20)),
          arguments: ProcessInfo.processInfo.environment["STUDIO_LSP_WEB_ONLY"] == "1" ? ["typescript", "javascript"] : ["go", "python", "typescript", "javascript", "rust", "c", "csharp", "java", "kotlin"])
    func serversInTheSandbox(_ language: String) async throws {
        let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"]!)
        let probe = try #require(LiveLanguageServerTests.probes[language])
        let folder = "/tmp/ais-lsp/\(language)"
        _ = try await host.run("rm -rf \(folder) && mkdir -p \(folder)", in: "/tmp", timeout: .seconds(30))
        for (name, text) in probe.files { try await host.write(Data(text.utf8), to: folder + "/" + name) }
        if let setup = probe.setup {
            let ran = try await host.run(setup, in: folder, timeout: .seconds(600))
            #expect(ran.status == 0, "\(language): \(ran.output.suffix(600))")
        }
        let path = folder + "/" + probe.file
        try await host.write(Data(probe.broken.utf8), to: path)
        let (spec, languageID) = try #require(LanguageServerSpec.forFile(probe.file))
        let server = try await LanguageServer.start(spec, root: folder, on: host)
        let errors = Task {
            for await published in server.diagnostics where published.path == path && published.items.contains(where: { $0.severity == .error }) {
                return published.items
            }
            return []
        }
        await server.open(path, languageID: languageID, text: probe.broken)
        let found = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await errors.value } onCancel: { errors.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(180)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        #expect(!found.isEmpty, "\(language): no error diagnostics")
        var labels: [String] = []
        for _ in 0..<20 {
            labels = (try? await server.completion(path, at: probe.complete.0))?.map(\.label) ?? []
            if labels.contains(where: { $0.hasPrefix(probe.complete.1) }) { break }
            try await Task.sleep(for: .seconds(3))
        }
        #expect(labels.contains { $0.hasPrefix(probe.complete.1) }, "\(language): \(labels.prefix(20))")
        let targets = try await server.definition(path, at: probe.definition.0)
        #expect(targets.first?.range.start.line == probe.definition.1, "\(language): \(targets)")
        if language == "typescript" {
            #expect(await clearsAfterEdit(server, path: path, text: "const count: number = 1;\n"))
        }
        await server.stop()
    }
}

extension LiveLanguageServerTests {
    /// gopls formats a file and renames a function across the files that use it.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/.go/bin/gopls") || FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/go/bin/gopls")),
          .timeLimit(.minutes(3)))
    func formatsAndRenames() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "module probe\n\ngo 1.22\n".write(toFile: folder + "/go.mod", atomically: true, encoding: .utf8)
        let main = "package main\n\nfunc main(){\nprintln(greet( \"ann\" ))\n}\n"
        let other = "package main\n\nfunc greet(name string) string { return \"hi \" + name }\n"
        try main.write(toFile: folder + "/main.go", atomically: true, encoding: .utf8)
        try other.write(toFile: folder + "/greet.go", atomically: true, encoding: .utf8)
        let (spec, languageID) = try #require(LanguageServerSpec.forFile("main.go"))
        let server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        await server.open(folder + "/main.go", languageID: languageID, text: main)
        await server.open(folder + "/greet.go", languageID: languageID, text: other)
        let (formats, renames) = (await server.formats, await server.renames)
        #expect(formats && renames)

        let about = try await server.hover(folder + "/main.go", at: LSPPosition(line: 3, character: 9))
        #expect(about?.contains("func greet(name string) string") == true, "\(about ?? "nil")")

        let formatted = LSPTextEdit.apply(try await server.format(folder + "/main.go", tabSize: 4, insertSpaces: false), to: main)
        #expect(formatted == "package main\n\nfunc main() {\n\tprintln(greet(\"ann\"))\n}\n", "\(formatted)")

        var renamed: [String: [LSPTextEdit]] = [:]
        for _ in 0..<10 {
            renamed = (try? await server.rename(folder + "/greet.go", at: LSPPosition(line: 2, character: 6), to: "welcome")) ?? [:]
            if renamed.count == 2 { break }
            try await Task.sleep(for: .seconds(1))
        }
        #expect(Set(renamed.keys) == [folder + "/main.go", folder + "/greet.go"], "\(renamed)")
        #expect(LSPTextEdit.apply(renamed[folder + "/main.go"] ?? [], to: main).contains("welcome( \"ann\" )"))
        #expect(LSPTextEdit.apply(renamed[folder + "/greet.go"] ?? [], to: other).contains("func welcome(name string)"))
        await server.stop()
    }
}

extension LiveSandboxLanguageServerTests {
    /// Ruff, the linter beside Python's server, reports an unused import.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"] != nil), .timeLimit(.minutes(5)))
    func ruffLintsInTheSandbox() async throws {
        let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"]!)
        let folder = "/tmp/ais-lsp/ruff"
        _ = try await host.run("rm -rf \(folder) && mkdir -p \(folder)", in: "/tmp", timeout: .seconds(30))
        let text = "import os\n\nprint('hi')\n"
        try await host.write(Data(text.utf8), to: folder + "/app.py")
        let spec = try #require(LanguageServerSpec.linters(for: "app.py").first)
        let server = try await LanguageServer.start(spec, root: folder, on: host)
        let found = Task {
            for await published in server.diagnostics where !published.items.isEmpty { return published.items }
            return []
        }
        await server.open(folder + "/app.py", languageID: "python", text: text)
        let items = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await found.value } onCancel: { found.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(60)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        #expect(items.contains { $0.message.contains("os") && $0.source?.lowercased().contains("ruff") == true }, "\(items)")
        await server.stop()
    }
}

extension LiveLanguageServerTests {
    /// gopls offers to add a missing import; its edits, or its command's applyEdit, add it.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/.go/bin/gopls") || FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/go/bin/gopls")),
          .timeLimit(.minutes(3)))
    func aQuickFixAddsTheImport() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "module probe\n\ngo 1.22\n".write(toFile: folder + "/go.mod", atomically: true, encoding: .utf8)
        let text = "package main\n\nfunc main() {\n\tprintln(strings.ToUpper(\"x\"))\n}\n"
        let path = folder + "/main.go"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let (spec, languageID) = try #require(LanguageServerSpec.forFile("main.go"))
        let server = try await LanguageServer.start(spec, root: folder, on: LocalHost())
        let applied = AsyncStream.makeStream(of: [String: [LSPTextEdit]].self)
        await server.onApplyEdit { edits in
            applied.continuation.yield(edits)
            return true
        }
        let problems = Task {
            for await published in server.diagnostics where published.path == path && !published.items.isEmpty { return published.items }
            return []
        }
        await server.open(path, languageID: languageID, text: text)
        let found = await problems.value
        let problem = try #require(found.first { $0.message.contains("strings") }, "\(found)")
        let actions = try await server.codeActions(path, range: problem.range, problems: [problem])
        let fix = try #require(actions.first { $0.title.localizedCaseInsensitiveContains("import") }, "\(actions.map(\.title))")
        var edits = fix.edits
        if edits.isEmpty, let command = fix.command {
            async let made = applied.stream.first { _ in true }
            try await server.run(command)
            edits = await made ?? [:]
        }
        let fixed = LSPTextEdit.apply(edits[path] ?? [], to: text)
        #expect(fixed.contains("import \"strings\""), "\(fix.title): \(fixed)")
        await server.stop()
    }
}

extension LiveSandboxLanguageServerTests {
    /// ESLint, the linter beside the TypeScript server, reports what the project's own config says.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"] != nil), .timeLimit(.minutes(8)))
    func eslintLintsInTheSandbox() async throws {
        let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"]!)
        let folder = "/tmp/ais-lsp/eslint"
        _ = try await host.run("rm -rf \(folder) && mkdir -p \(folder)", in: "/tmp", timeout: .seconds(30))
        try await host.write(Data("{\"name\": \"probe\", \"type\": \"module\", \"devDependencies\": {\"eslint\": \"^9\"}}\n".utf8), to: folder + "/package.json")
        try await host.write(Data("export default [{ rules: { 'no-unused-vars': 'error' } }];\n".utf8), to: folder + "/eslint.config.mjs")
        let installed = try await host.run("npm install --no-audit --no-fund", in: folder, timeout: .seconds(600))
        try #require(installed.status == 0, "\(installed.output.suffix(600))")
        let text = "const unused = 1;\nconsole.log('hi');\n"
        try await host.write(Data(text.utf8), to: folder + "/app.js")
        let spec = try #require(LanguageServerSpec.linters(for: "app.js").first { $0.id == "eslint" })
        let server = try await LanguageServer.start(spec, root: folder, on: host)
        let found = Task {
            for await published in server.diagnostics where !published.items.isEmpty { return published.items }
            return []
        }
        await server.open(folder + "/app.js", languageID: "javascript", text: text)
        let items = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await found.value } onCancel: { found.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(120)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        let log = await server.log.suffix(800)
        #expect(items.contains { $0.message.contains("unused") && $0.source?.lowercased().contains("eslint") == true }, "\(items) \(log)")
        #expect(await clearsAfterEdit(server, path: folder + "/app.js", text: "console.log('hi');\n"))
        await server.stop()
    }

    /// A Vue single-file component: TypeScript (with the Vue plugin) finds the script's error, the Vue server
    /// completes in the template, asking tsserver through the relay as the editor passes it on.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"] != nil), .timeLimit(.minutes(15)))
    func vueInTheSandbox() async throws {
        let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"]!)
        let folder = "/tmp/ais-lsp/vue"
        _ = try await host.run("rm -rf \(folder) && mkdir -p \(folder)", in: "/tmp", timeout: .seconds(30))
        try await host.write(Data("{\"name\": \"probe\", \"private\": true, \"type\": \"module\", \"dependencies\": {\"vue\": \"^3\"}}\n".utf8), to: folder + "/package.json")
        try await host.write(Data("{\"compilerOptions\": {\"strict\": true, \"module\": \"esnext\", \"moduleResolution\": \"bundler\", \"jsx\": \"preserve\"}, \"include\": [\"*.vue\", \"*.ts\"]}\n".utf8), to: folder + "/tsconfig.json")
        let vue = try #require(LanguageServerSpec.forFile("App.vue")).spec
        let installed = try await host.run("command -v vue-language-server && npm install --no-audit --no-fund", in: folder, timeout: .seconds(900))
        try #require(installed.status == 0, "\(installed.output.suffix(600))")
        let text = "<script setup lang=\"ts\">\nconst text = 'a'\nconst count: number = 'x'\n</script>\n\n<template>\n  <div>{{ text. }}</div>\n</template>\n"
        let path = folder + "/App.vue"
        try await host.write(Data(text.utf8), to: path)
        let typescript = try #require(LanguageServerSpec.companions(for: "App.vue").first)
        let tsserver = try await LanguageServer.start(typescript, root: folder, on: host)
        let server = try await LanguageServer.start(vue, root: folder, on: host)
        let relayed = Counter()
        await server.onTSServerRequest { command, arguments in
            await relayed.add()
            guard let answer = try? await tsserver.execute("typescript.tsserverRequest", [.string(command), arguments]) else { return nil }
            return answer["body"] ?? answer
        }
        let errors = Task {
            for await published in tsserver.diagnostics where published.path == path && published.items.contains(where: { $0.severity == .error }) { return published.items }
            return []
        }
        await tsserver.open(path, languageID: "vue", text: text)
        await server.open(path, languageID: "vue", text: text)
        let found = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await errors.value } onCancel: { errors.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(180)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        let tsLog = await tsserver.log.suffix(600)
        #expect(found.contains { $0.range.start.line == 2 }, "\(found) \(tsLog)")
        var labels: [String] = []
        for _ in 0..<20 {
            let here = LSPPosition(line: 6, character: 15)
            labels = ((try? await server.completion(path, at: here)) ?? []).map(\.label) + ((try? await tsserver.completion(path, at: here)) ?? []).map(\.label)
            if labels.contains("length") { break }
            try await Task.sleep(for: .seconds(3))
        }
        let vueLog = await server.log.suffix(600)
        #expect(labels.contains("length"), "\(labels.prefix(20)) \(vueLog)")
        #expect(await relayed.value > 0, "the Vue server asked tsserver nothing")
        let fixed = text.replacingOccurrences(of: "number = 'x'", with: "number = 1")
            .replacingOccurrences(of: "text. }}", with: "text.length }}")
        await server.change(path, text: fixed)
        #expect(await clearsAfterEdit(tsserver, path: path, text: fixed))
        await server.stop()
        await tsserver.stop()
    }

    /// An Angular component beside TypeScript: the template's unknown property is an error, and its fields complete.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"] != nil), .timeLimit(.minutes(15)))
    func angularInTheSandbox() async throws {
        let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_LSP_SANDBOX"]!)
        let folder = "/tmp/ais-lsp/angular"
        _ = try await host.run("rm -rf \(folder) && mkdir -p \(folder)", in: "/tmp", timeout: .seconds(30))
        try await host.write(Data("{\"name\": \"probe\", \"private\": true}\n".utf8), to: folder + "/package.json")
        try await host.write(Data("{\"version\": 1, \"projects\": {}}\n".utf8), to: folder + "/angular.json")
        try await host.write(Data("{\"compilerOptions\": {\"strict\": true, \"experimentalDecorators\": true, \"module\": \"es2022\", \"target\": \"es2022\", \"moduleResolution\": \"bundler\"}, \"angularCompilerOptions\": {\"strictTemplates\": true}, \"files\": [\"app.component.ts\"]}\n".utf8), to: folder + "/tsconfig.json")
        let angular = try #require(LanguageServerSpec.companions(for: "app.component.ts").first)
        let installed = try await host.run("command -v ngserver && npm install --no-audit --no-fund @angular/core @angular/common rxjs typescript@6", in: folder, timeout: .seconds(900))
        try #require(installed.status == 0, "\(installed.output.suffix(600))")
        let text = "import { Component } from '@angular/core';\n\n@Component({\n  selector: 'app-root',\n  template: `<p>{{ title }} {{ missing }}</p>`,\n})\nexport class AppComponent {\n  title = 'probe';\n}\n"
        let path = folder + "/app.component.ts"
        try await host.write(Data(text.utf8), to: path)
        let roots = try await WebProjectRoots.find(path: path, repository: "/tmp/ais-lsp", host: host)
        #expect(roots["angular"] == folder)
        #expect(roots["typescript"] == folder)
        let server = try await LanguageServer.start(angular, root: folder, on: host)
        let errors = Task {
            for await published in server.diagnostics where published.path == path && !published.items.isEmpty { return published.items }
            return []
        }
        await server.open(path, languageID: "typescript", text: text)
        let found = try await withThrowingTaskGroup(of: [LSPDiagnostic].self) { group in
            group.addTask {
                await withTaskCancellationHandler { await errors.value } onCancel: { errors.cancel() }
            }
            group.addTask { try await Task.sleep(for: .seconds(240)); return [] }
            let first = try await group.next() ?? []
            group.cancelAll()
            return first
        }
        let log = await server.log.suffix(800)
        #expect(found.contains { $0.message.contains("missing") }, "\(found) \(log)")
        var labels: [String] = []
        for _ in 0..<20 {
            labels = ((try? await server.completion(path, at: LSPPosition(line: 4, character: 19))) ?? []).map(\.label)
            if labels.contains("title") { break }
            try await Task.sleep(for: .seconds(3))
        }
        #expect(labels.contains("title"), "\(labels.prefix(20))")
        let fixed = text.replacingOccurrences(of: "{{ missing }}", with: "{{ title }}")
        #expect(await clearsAfterEdit(server, path: path, text: fixed))
        await server.stop()
    }
}

private actor Counter {
    private(set) var value = 0
    func add() { value += 1 }
}
