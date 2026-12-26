@testable import Environments
import Foundation
import AgentKit
@testable import Running
import Testing

@Suite struct VSCodeTasksTests {
    let tasks = """
    {
      "version": "2.0.0",
      "tasks": [
        {
          // A comment, and a trailing comma below.
          "label": "Debug: backend up",
          "type": "shell",
          "command": "docker compose -p dbg up -d && docker compose rm -sf openvpn",
          "options": { "cwd": "${workspaceFolder}/apps/backend", "env": { "HTTP_PORT": "8080", } },
          "problemMatcher": [],
        },
        {
          "label": "down",
          "type": "shell",
          "command": "docker",
          "args": ["compose", "-p", "it's", "down"],
          "options": { "cwd": "${workspaceFolder}/apps/backend" }
        },
        /* block comment */
        { "label": "all", "dependsOn": ["down", "Debug: backend up"] },
        { "label": "lint", "type": "npm", "script": "lint" },
        { "label": "url", "type": "process", "command": "echo", "args": ["http://a/b // not a comment"] }
      ]
    }
    """

    @Test func readsShellTasksWithFoldersAndVariables() throws {
        let found = VSCodeTasks.parse(tasks, workspace: "/w")
        #expect(found.map(\.name) == ["Debug: backend up", "down", "all", "url"])
        let up = try #require(found.first)
        #expect(up.steps == [.init(command: "docker compose -p dbg up -d && docker compose rm -sf openvpn", folder: "/w/apps/backend", environment: ["HTTP_PORT": "8080"])])
        #expect(up.script == "cd '/w/apps/backend' && export HTTP_PORT='8080' && docker compose -p dbg up -d && docker compose rm -sf openvpn")
        #expect(found[1].command == "docker compose -p 'it'\\''s' down")
        #expect(found[3].command == "echo 'http://a/b // not a comment'")
    }

    @Test func dependenciesRunFirst() throws {
        let all = try #require(VSCodeTasks.parse(tasks, workspace: "/w").first { $0.name == "all" })
        #expect(all.steps.map(\.command).count == 2)
        #expect(all.steps[0].command.hasPrefix("docker compose -p"))
        #expect(all.script.hasPrefix("(cd '/w/apps/backend' && docker compose"))
    }

    @Test func variables() {
        #expect(Variables.expand("${workspaceFolder:ai-studio}/build", workspace: "/a/ai-studio") == "/a/ai-studio/build")
        #expect(Variables.expand("${workspaceFolder:other}", workspace: "/a/proj") == "${workspaceFolder:other}")
        #expect(Variables.expand("${workspaceFolderBasename}:${env:HOME}/x", workspace: "/a/proj") == "proj:${HOME}/x")
    }
}

@Suite struct DiscoveryTests {
    @Test func makefileTargets() {
        let text = """
        APP_NAME=chat
        PROTO_DIR := proto/v1
        .PHONY: all proto
        all: proto

        proto:
        \tprotoc -I a:b
        proto-dart: proto
        %.o: %.c
        $(OUT): x
        build test: deps
        """
        #expect(Makefile.targets(text) == ["all", "proto", "proto-dart", "build", "test"])
    }

    @Test func packageScriptsKeepTheirOrder() {
        #expect(PackageScripts.names(#"{"scripts": {"dev": "vite", "build": "vite build", "test": "vitest"}}"#) == ["dev", "build", "test"])
    }

    @Test func languageCommands() {
        let flutter = RunDiscovery.configurations(file: "pubspec.yaml", place: "apps/frontend", folder: "/w/apps/frontend", workspace: "/w", text: "dependencies:\n  flutter:\n    sdk: flutter\n", siblings: [])
        #expect(flutter.first?.script == "cd '/w/apps/frontend' && flutter run")
        let pnpm = RunDiscovery.configurations(file: "package.json", place: "", folder: "/w", workspace: "/w", text: #"{"scripts":{"dev":"x"}}"#, siblings: ["package.json", "pnpm-lock.yaml"])
        #expect(pnpm.map(\.command) == ["pnpm run dev"])
        #expect(RunDiscovery.configurations(file: "go.mod", place: "svc", folder: "/w/svc", workspace: "/w", text: nil, siblings: []).first?.command == "go run .")
    }

    /// Discovery on this Mac, over a folder made for the test.
    @Test func findsFilesOnTheHost() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "run-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "svc/node_modules/x"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appending(path: ".vscode"), withIntermediateDirectories: true)
        try "build:\n\techo hi\n".write(to: folder.appending(path: "Makefile"), atomically: true, encoding: .utf8)
        try "module x\n".write(to: folder.appending(path: "svc/go.mod"), atomically: true, encoding: .utf8)
        try "{}".write(to: folder.appending(path: "svc/node_modules/x/package.json"), atomically: true, encoding: .utf8)
        try #"{"tasks":[{"label":"hello","type":"shell","command":"echo hello"}]}"#.write(to: folder.appending(path: ".vscode/tasks.json"), atomically: true, encoding: .utf8)
        let found = await RunDiscovery.discover(on: LocalHost(), folders: [folder.path(percentEncoded: false)])
        #expect(found.map(\.name) == ["make build", "hello", "go run .", "go test ./...", "go build ./..."])
    }
}

@Suite struct RunningCommandTests {
    @Test func streamsOutputAndStatus() async {
        let command = LocalHost().start("echo один; echo two >&2; exit 3", in: "/tmp")
        var text = ""
        var status: Int32?
        for await event in command.events {
            switch event {
            case .output(let chunk): text += chunk
            case .exited(let code): status = code
            case .failed: break
            }
        }
        #expect(text.contains("один") && text.contains("two"))
        #expect(status == 3)
    }

    @Test func stopEndsWhatTheCommandStarted() async throws {
        let marker = "ais-stop-\(UUID().uuidString.prefix(8))"
        let command = LocalHost().start("sh -c 'sleep 30; echo \(marker)' & wait", in: "/tmp")
        try await Task.sleep(for: .milliseconds(500))
        command.stop()
        var text = ""
        for await event in command.events { if case .output(let chunk) = event { text += chunk } }
        let left = try await LocalHost().run("pgrep -f 'sleep 30; echo \(marker)' || true", in: "/tmp", timeout: .seconds(10))
        #expect(left.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!text.contains(marker))
    }

    @Test func decoderWaitsForSplitCharacters() {
        var decoder = OutputDecoder()
        let bytes = Data("ж\r\n".utf8)
        #expect(decoder.decode(bytes.prefix(1)) == nil)
        #expect(decoder.decode(bytes.dropFirst(1)) == "ж\n")
    }

    /// Over SSH, when `SSH_LIVE_HOST` names a host: stopping hangs the remote command up.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"] != nil))
    func stopOverSSH() async throws {
        let host = SSHHost(host: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"]!)
        let marker = "ais-\(UUID().uuidString.prefix(8))"
        let command = host.start("echo started; sleep 120 # \(marker)", in: "/tmp")
        var text = ""
        for await event in command.events {
            if case .output(let chunk) = event { text += chunk; if text.contains("started") { command.stop() } }
        }
        try await Task.sleep(for: .seconds(1))
        let left = try await host.run("pgrep -f '\(marker)' | grep -v $$ || true", in: "/tmp", timeout: .seconds(20))
        let stillRunning = left.output.contains { $0.isNumber }
        #expect(!stillRunning, "still running: \(left.output)")
    }
}

@Suite struct EntryPointTests {
    @Test func goMainTestsAndBenchmarks() {
        let main = EntryPoints.find(fileName: "main.go", text: "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println(1)\n}\n")
        #expect(main == [EntryPoint(line: 5, kind: .main, name: "main", language: .go)])
        let library = EntryPoints.find(fileName: "lib.go", text: "package lib\n\nfunc main() {}\n")
        #expect(library.isEmpty)
        let tests = EntryPoints.find(fileName: "x_test.go", text: "package x\n\nfunc TestParse(t *testing.T) {}\nfunc helper(t *testing.T) {}\nfunc BenchmarkParse(b *testing.B) {}\n")
        #expect(tests.map(\.name) == ["TestParse", "BenchmarkParse"])
        #expect(tests[0].runConfiguration(folder: "/w/x", file: "x_test.go")?.script == "cd '/w/x' && go test -run '^TestParse$' -v .")
        #expect(tests[1].profileConfiguration(folder: "/w/x", file: "x_test.go")?.command.contains("go tool pprof -top") == true)
        // A main is profiled as go-runner does it, through a test added with -overlay; EntryCommandsTests runs it.
        #expect(main[0].profileConfiguration(folder: "/w", file: "main.go")?.command.contains("-overlay=") == true)
        #expect(main[0].releaseConfiguration(folder: "/w", file: "main.go")?.command.contains("-trimpath") == true)
    }

    @Test func otherLanguages() {
        #expect(EntryPoints.find(fileName: "app.py", text: "def f(): pass\n\nif __name__ == \"__main__\":\n    f()\n").map(\.line) == [3])
        let rust = EntryPoints.find(fileName: "lib.rs", text: "fn main() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn adds() {}\n}\n")
        #expect(rust.map(\.name) == ["main", "adds"])
        #expect(EntryPoints.find(fileName: "a.c", text: "#include <stdio.h>\nint main(void) { return 0; }\n").map(\.line) == [2])
    }

    @Test func javaMainsAndJUnitTests() {
        let app = "package demo.app;\n\nimport java.util.List;\n\npublic final class Main {\n    public static void main(String[] args) {\n        System.out.println(List.of(1));\n    }\n}\n"
        #expect(EntryPoints.find(fileName: "Main.java", text: app) == [EntryPoint(line: 6, kind: .main, name: "demo.app.Main", language: .java)])
        // Java 21's instance main, in a file whose class is implicit.
        #expect(EntryPoints.find(fileName: "Hello.java", text: "void main() {\n    System.out.println(1);\n}\n").map(\.name) == ["Hello"])
        let tests = EntryPoints.find(fileName: "MathTest.java", text: "class MathTest {\n    @Test\n    void adds() {}\n\n    @ParameterizedTest\n    @ValueSource(ints = {1})\n    public void many(int n) {}\n\n    void helper() {}\n}\n")
        #expect(tests.map(\.name) == ["MathTest#adds", "MathTest#many"])
        let run = tests[0].runConfiguration(folder: "/w/src/test/java", file: "MathTest.java")?.script ?? ""
        #expect(run.contains("mvn -q test -Dtest='MathTest#adds'") && run.contains("$gradle test --tests 'MathTest.adds'"))
    }

    @Test func kotlinMainsAndTests() {
        let app = "@file:JvmName(\"App\")\npackage demo.app\n\nfun main(args: Array<String>) {\n    println(args.size)\n}\n"
        #expect(EntryPoints.find(fileName: "app.kt", text: app) == [EntryPoint(line: 4, kind: .main, name: "demo.app.App", language: .kotlin)])
        // The file's class by its name; a main inside a class isn't the file's.
        #expect(EntryPoints.find(fileName: "main.kt", text: "suspend fun main() {}\nclass X {\n    fun main() {}\n}\n").map(\.name) == ["MainKt"])
        let tests = EntryPoints.find(fileName: "MathTest.kt", text: "class MathTest {\n    @Test\n    fun adds() {}\n\n    @Test fun `adds two numbers`() {}\n\n    @ParameterizedTest\n    @ValueSource(ints = [1])\n    fun many(n: Int) {}\n\n    fun helper() {}\n}\n")
        #expect(tests.map(\.name) == ["MathTest#adds", "MathTest#adds two numbers", "MathTest#many"])
        #expect(tests.map(\.line) == [3, 5, 9])
        let run = tests[0].runConfiguration(folder: "/w/src/test/kotlin", file: "MathTest.kt")?.script ?? ""
        #expect(run.contains("mvn -q test -Dtest='MathTest#adds'") && run.contains("$gradle test --tests 'MathTest.adds'"))
        let main = EntryPoints.find(fileName: "app.kt", text: app)[0].runConfiguration(folder: "/w", file: "app.kt")?.script ?? ""
        #expect(main.contains("exec.mainClass='demo.app.App'") && main.contains("kotlinc 'app.kt' -include-runtime"))
    }

    /// A lone Java file runs through Java's source launcher, with Homebrew's OpenJDK where macOS has only its stub.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/opt/openjdk/bin/java")))
    func aLoneJavaFileRuns() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "java-\(UUID().uuidString.prefix(8))").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "public class Hello {\n    public static void main(String[] args) {\n        System.out.println(\"hello \" + (2 + 3));\n    }\n}\n"
        try text.write(toFile: folder + "/Hello.java", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "Hello.java", text: text).first)
        let run = try #require(entry.runConfiguration(folder: folder, file: "Hello.java"))
        let ran = try await LocalHost().run(run.script, in: folder, timeout: .seconds(120))
        #expect(ran.status == 0 && ran.output.contains("hello 5"), "\(ran.output)")
    }

    @Test func makefileTargetsAreEntryPoints() {
        let text = "APP := x\nexport GOFLAGS:=-mod=mod\n.PHONY: build\nbuild: deps\n\tgo build ./...\n\nproto-dart test: build\n%.o: %.c\n"
        let found = EntryPoints.find(fileName: "Makefile", text: text)
        #expect(found.map(\.name) == ["build", "proto-dart", "test"])
        #expect(found.map(\.line) == [4, 7, 7])
        #expect(found[0].runConfiguration(folder: "/w", file: "Makefile")?.script == "cd '/w' && make -f 'Makefile' build")
        #expect(found[0].title == "make build" && found[0].signature == "make build")
        #expect(found[0].releaseConfiguration(folder: "/w", file: "Makefile") == nil)
        #expect(found[0].profileConfiguration(folder: "/w", file: "Makefile") == nil)
        #expect(EntryPoints.find(fileName: "rules.mk", text: "lint:\n\ttrue\n").map(\.name) == ["lint"])
        #expect(EntryPoints.find(fileName: "GNUmakefile", text: "all:\n").first?.runConfiguration(folder: "/w", file: "GNUmakefile")?.command == "make -f 'GNUmakefile' all")
    }

    @Test func rustRunsTheFilesOwnTarget() {
        let tests = EntryPoints.find(fileName: "lib.rs", text: "#[cfg(test)]\nmod tests {\n    #[test]\n    fn adds() {}\n}\n")
        // Matched by name: `--exact adds` would miss `tests::adds`.
        #expect(tests[0].runConfiguration(folder: "/w/src", file: "lib.rs")?.command == "cargo test 'adds' -- --nocapture")
        #expect(tests[0].runConfiguration(folder: "/w/tests", file: "api.rs")?.command == "cargo test --test 'api' 'adds' -- --nocapture")
        let main = EntryPoints.find(fileName: "tool.rs", text: "#[tokio::main]\nasync fn main() {}\n")
        #expect(main.map(\.line) == [2])
        #expect(main[0].runConfiguration(folder: "/w/src/bin", file: "tool.rs")?.command == "cargo run --bin 'tool'")
        #expect(main[0].runConfiguration(folder: "/w/src/bin/tool", file: "main.rs")?.command == "cargo run --bin 'tool'")
        #expect(main[0].runConfiguration(folder: "/w/examples", file: "demo.rs")?.command == "cargo run --example 'demo'")
        #expect(main[0].releaseConfiguration(folder: "/w/src", file: "main.rs")?.command == "cargo run --release")
        #expect(main[0].signature == "fn main()")
    }

    @Test func cFamilyUsesItsCompiler() {
        let main = EntryPoint(line: 1, kind: .main, name: "main", language: .c)
        #expect(main.runConfiguration(folder: "/w", file: "a.c")?.command.hasPrefix("cc -g -O0 'a.c'") == true)
        #expect(main.runConfiguration(folder: "/w", file: "a.cpp")?.command.hasPrefix("c++ -g -O0 'a.cpp'") == true)
        #expect(main.runConfiguration(folder: "/w", file: "a.m")?.command.hasPrefix("cc -fobjc-arc -framework Foundation") == true)
        #expect(main.releaseConfiguration(folder: "/w", file: "a.cc")?.command.hasPrefix("c++ -O2") == true)
    }

    @Test func dartMainsAndTests() {
        let main = EntryPoints.find(fileName: "main.dart", text: "import 'x.dart';\n\nFuture<void> main() async {}\n")
        #expect(main == [EntryPoint(line: 3, kind: .main, name: "main", language: .dart)])
        #expect(EntryPoints.find(fileName: "app.dart", text: "main() => runApp(App());\n").map(\.line) == [1])
        // Tests only count in a test file.
        #expect(EntryPoints.find(fileName: "util.dart", text: "void f() {\n  test('x', () {});\n}\n").isEmpty)
        let tests = EntryPoints.find(fileName: "a_test.dart", text: "void main() {\n  group(\"parse\", () {\n    test('reads it', () {});\n    testWidgets('shows it', (t) async {});\n  });\n}\n")
        #expect(tests.map(\.name) == ["main", "parse", "reads it", "shows it"])
        let run = main[0].runConfiguration(folder: "/w/app/lib", file: "main.dart")?.command ?? ""
        #expect(run.contains("flutter run $device -t \"$rel\"") && run.contains("dart run \"$rel\""))
        #expect(main[0].releaseConfiguration(folder: "/w/app/lib", file: "main.dart")?.command.contains("flutter run --release") == true)
        #expect(main[0].profileConfiguration(folder: "/w/app/lib", file: "main.dart")?.command.contains("flutter run --profile") == true)
        let byName = tests[3].runConfiguration(folder: "/w/app/test", file: "a_test.dart")?.command ?? ""
        #expect(byName.contains("flutter test $testDevice \"$rel\" --plain-name 'shows it'"))
        #expect(tests[0].runConfiguration(folder: "/w/app/test", file: "a_test.dart")?.command.contains("flutter test $testDevice \"$rel\"; else") == true)
        #expect(tests[0].releaseConfiguration(folder: "/w/app/test", file: "a_test.dart") == nil)
        #expect(main[0].signature == "main()")
    }

    @Test func pythonSignature() {
        let main = EntryPoints.find(fileName: "app.py", text: "if __name__ == '__main__':\n    pass\n")
        #expect(main[0].signature == "if __name__ == \"__main__\"")
        #expect(main[0].runConfiguration(folder: "/w", file: "app.py")?.command.hasSuffix("\"$py\" 'app.py'") == true)
    }
}

/// In the sandbox named by `SANDBOX_LIVE_NAME`: stopping a run ends the command inside.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(2)))
func stopInTheSandbox() async throws {
    let host = SandboxHost(name: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"]!)
    let marker = "ais-\(UUID().uuidString.prefix(8))"
    // The child ignores TERM and carries the marker in its own argv, even after its parent exits.
    let command = host.start("sh -c 'trap \"\" TERM; echo started; sleep 120; exit 0' \(marker) & wait", in: "/tmp")
    var text = ""
    for await event in command.events {
        if case .output(let chunk) = event { text += chunk; if text.contains("started") { command.stop() } }
    }
    #expect(text.contains("started"))
    try await Task.sleep(for: .seconds(4))
    let left = try await host.run("pgrep -f '\(marker)' | grep -v $$ || true", in: "/tmp", timeout: .seconds(30))
    let stillRunning = left.output.contains { $0.isNumber }
    #expect(!stillRunning, "still running: \(left.output)")
}

/// A run panel in memory: runs finish when told.
actor FakeRuns: RunController {
    var statuses: [String: RunStatus] = [:]
    var finishWith: RunStatus.State = .exited(0)

    func configurations() async -> [RunConfiguration] {
        [RunConfiguration(name: "make test", source: .make, steps: [.init(command: "make test", folder: "/w")])]
    }

    func start(_ name: String) async throws {
        guard name == "make test" else { throw RunToolError("No configuration “\(name)”.") }
        statuses[name] = RunStatus(state: .running, output: "running tests\n")
        let end = finishWith
        Task { try? await Task.sleep(for: .milliseconds(400)); self.finish(name, end) }
    }

    func finish(_ name: String, _ state: RunStatus.State) {
        statuses[name] = RunStatus(state: state, output: "running tests\nok\n")
    }

    func status(_ name: String) async -> RunStatus? { statuses[name] }
    func stop(_ name: String) async { statuses[name] = RunStatus(state: .stopped, output: statuses[name]?.output ?? "") }
    func setFinish(_ state: RunStatus.State) { finishWith = state }
}

@Suite struct RunToolsTests {
    @Test func verboseRunsKeepEarlyErrorsAndOfferRawOutput() {
        let warning = "a.swift:1: warning: repeated\n"
        let output = String(repeating: warning, count: 100) + "b.swift:9: error: missing symbol\n"
            + String(repeating: "compiling\n", count: 2_000) + "BUILD FAILED"
        let status = RunStatus(state: .exited(1), output: output)
        let text = RunTools.describe(status)
        #expect(text.count < 4_800)
        #expect(text.contains("L101 b.swift:9: error: missing symbol\n  compiling"))
        #expect(text.components(separatedBy: "warning: repeated").count == 2)
        #expect(text.hasSuffix("BUILD FAILED"))
        #expect(RunTools.describe(status, raw: true).hasSuffix(String(output.suffix(12_000))))
        let page = RunTools.describe(status, startLine: 101)
        #expect(page.contains("\n\nb.swift:9: error: missing symbol\ncompiling"))
        #expect(page.contains("continue with start_line="))
    }

    @Test func compactOutputPreservesShortLogsAndBoundsLongLines() {
        #expect(RunTools.excerpt("ok\n") == "ok\n")
        #expect(RunTools.excerpt(String(repeating: "я", count: 50_000)).count < 4_800)
    }

    func tool(_ name: String, _ tools: RunTools) -> any AgentKit.Tool {
        tools.all.first { $0.spec.name == name }!
    }

    @Test func runWaitsForTheEndAndReportsIt() async throws {
        let runs = FakeRuns()
        let tools = RunTools(controller: runs, isSandbox: false)
        #expect(try await tool("list_run_configurations", tools).call(.object([:])).content.contains("make test\tmake test"))
        let result = try await tool("run_configuration", tools).call(.object(["name": .string("make test")]))
        #expect(result.content.hasPrefix("Exited with status 0."))
        #expect(!result.isError)
        await runs.setFinish(.exited(2))
        #expect(try await tool("run_configuration", tools).call(.object(["name": .string("make test")])).isError)
    }

    @Test func aServerKeepsRunning() async throws {
        let runs = FakeRuns()
        await runs.setFinish(.running)
        let tools = RunTools(controller: runs, isSandbox: true)
        let result = try await tool("run_configuration", tools).call(.object(["name": .string("make test"), "wait_seconds": .number(1)]))
        #expect(result.content.hasPrefix("Still running."))
        #expect(try await tool("stop_run", tools).call(.object(["name": .string("make test")])).content == "Stopped “make test”.")
        #expect(try await tool("read_run_output", tools).call(.object(["name": .string("make test")])).content.hasPrefix("Stopped."))
    }

    @Test func risk() {
        #expect(RunTools(controller: FakeRuns(), isSandbox: false).all.first { $0.spec.name == "run_configuration" }?.spec.alwaysAsks == true)
        #expect(RunTools(controller: FakeRuns(), isSandbox: true).all.first { $0.spec.name == "run_configuration" }?.spec.risk == .write)
    }
}
