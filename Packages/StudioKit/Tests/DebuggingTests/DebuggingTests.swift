import AgentKit
@testable import Debugging
import Running
import Environments
import Foundation
import Testing

@Suite struct LaunchJSONTests {
    /// t.project's configurations, cut down.
    let launch = """
    {
      "version": "0.2.0",
      "configurations": [
        {
          "name": "Debug: iam", "type": "go", "debugAdapter": "dlv-dap", "request": "attach", "mode": "remote",
          "host": "127.0.0.1", "port": 40010,
          "substitutePath": [{ "from": "${workspaceFolder}/apps/backend/iam", "to": "/app/src/iam" }]
        },
        {
          "name": "Debug: compat", "type": "python", "request": "attach",
          "connect": { "host": "127.0.0.1", "port": 5678 },
          "pathMappings": [{ "localRoot": "${workspaceFolder}/apps/backend/compat", "remoteRoot": "/app" }],
        },
        {
          "name": "Mobile: developing", "type": "dart", "request": "launch", "program": "lib/main_dev.dart",
          "cwd": "${workspaceFolder}/apps/frontend",
          // A comment.
          "toolArgs": ["--dart-define=API_BASE_URL=http://localhost:8080"]
        },
        { "name": "Native", "type": "lldb", "request": "launch", "program": "${workspaceFolder}/a.out", "env": { "A": "1" } },
        { "name": "Web", "type": "node", "request": "launch" }
      ],
      "compounds": [{ "name": "Debug: backend", "preLaunchTask": "Debug: backend up", "configurations": ["Debug: iam", "Debug: compat"] }]
    }
    """

    @Test func readsConfigurationsAndCompounds() throws {
        let (configurations, compounds) = LaunchConfigurations.parse(launch, workspace: "/w")
        #expect(configurations.map(\.name) == ["Debug: iam", "Debug: compat", "Mobile: developing", "Native", "Web"])
        #expect(configurations[0].arguments["substitutePath"]?.arrayValue?.first?["from"]?.stringValue == "/w/apps/backend/iam")
        #expect(configurations[2].folder == "/w/apps/frontend")
        #expect(compounds == [DebugCompound(name: "Debug: backend", configurations: ["Debug: iam", "Debug: compat"], preLaunchTask: "Debug: backend up")])
    }

    @Test func choosesAdapters() throws {
        let configurations = LaunchConfigurations.parse(launch, workspace: "/w").configurations
        #expect(try DebugAdapters.start(for: configurations[0], onMac: true) == .connect(address: "127.0.0.1", port: 40010))
        #expect(try DebugAdapters.start(for: configurations[1], onMac: true) == .connect(address: "127.0.0.1", port: 5678))
        #expect(try DebugAdapters.start(for: configurations[2], onMac: true) == .stdio(command: "flutter debug_adapter"))
        // Without Flutter's arguments the package's pubspec.yaml decides; a test file goes to the test mode.
        let plain = DebugAdapters.dartAdapter(.object(["program": .string("bin/main.dart")]))
        #expect(plain.hasPrefix("sh -c ") && plain.contains("exec flutter debug_adapter;") && plain.contains("exec dart debug_adapter;"))
        #expect(DebugAdapters.dartAdapter(.object(["program": .string("test/a_test.dart")])).contains("exec dart debug_adapter --test"))
        #expect(DebugAdapters.dartAdapter(.object(["program": .string("integration_test/app_test.dart"), "deviceId": .string("macos")])) == "flutter debug_adapter --test")
        #expect(try DebugAdapters.start(for: configurations[3], onMac: true) == .stdio(command: "xcrun lldb-dap"))
        #expect(try DebugAdapters.start(for: configurations[3], onMac: false) == .stdio(command: "lldb-dap"))
        guard case .server = try DebugAdapters.start(for: configurations[4], onMac: true) else { Issue.record("node goes to js-debug"); return }
        #expect(throws: DAPError.self) { try DebugAdapters.start(for: DebugConfiguration(name: "X", type: "php", request: "launch", arguments: .object([:]), workspace: "/w"), onMac: true) }
        #expect(DebugAdapters.requestArguments(configurations[3])["env"] == .array([.string("A=1")]))
    }

    @Test func goProgramInsideTheFolderGoesRelative() {
        let whole = DebugConfiguration(name: "a", type: "go", request: "launch", arguments: .object(["program": .string("/tmp/x/")]), workspace: "/tmp/x")
        #expect(DebugAdapters.requestArguments(whole)["program"] == .string("."))
        let command = DebugConfiguration(name: "b", type: "go", request: "launch", arguments: .object(["program": .string("/tmp/x/cmd/server")]), workspace: "/tmp/x")
        #expect(DebugAdapters.requestArguments(command)["program"] == .string("./cmd/server"))
        #expect(DebugAdapters.requestArguments(command)["mode"] == .string("debug"))
    }

    @Test func dlvListeningPort() {
        #expect(DebugAdapters.listeningPort(in: "DAP server listening at: 127.0.0.1:54321\n") == 54321)
        #expect(DebugAdapters.listeningPort(in: "DAP server listening at: [::]:40000") == 40000)
        #expect(DebugAdapters.listeningPort(in: "starting") == nil)
    }
}

@Suite struct DAPFramerTests {
    @Test func splitsMessagesAcrossReadsAndSkipsNoise() {
        var framer = DAPFramer()
        let one = #"{"seq":1,"type":"event","event":"initialized"}"#
        let two = #"{"seq":2,"type":"event","event":"output","body":{"output":"привет"}}"#
        let bytes = Data("Last login: today\n".utf8) + Data("Content-Length: \(one.utf8.count)\r\n\r\n\(one)".utf8)
            + Data("Content-Length: \(two.utf8.count)\r\n\r\n\(two)".utf8)
        var messages: [JSONValue] = []
        for index in stride(from: 0, to: bytes.count, by: 7) {
            messages += framer.append(bytes[index..<min(index + 7, bytes.count)])
        }
        #expect(messages.map { $0["event"]?.stringValue } == ["initialized", "output"])
        #expect(messages[1]["body"]?["output"]?.stringValue == "привет")
    }

    /// Dart's adapter sends a Content-Type header after the length.
    @Test func moreThanOneHeader() {
        var framer = DAPFramer()
        let body = #"{"seq":1,"type":"response","command":"initialize","request_seq":1,"success":true}"#
        let message = framer.append(Data("Content-Length: \(body.utf8.count)\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n\(body)".utf8))
        #expect(message.first?["command"]?.stringValue == "initialize")
    }

    @Test func errorText() {
        let message: JSONValue = .object(["body": .object(["error": .object(["format": .string("No file {path}"), "variables": .object(["path": .string("a.go")])])])])
        #expect(DAPClient.errorText(message) == "No file a.go")
    }
}

/// Debugging a Go program on this Mac with Delve, when `dlv` is installed: it stops at a breakpoint, shows its
/// stack and variables, and runs to the end.
@Suite(.serialized) struct LiveDebugTests {
    static var hasDelve: Bool {
        FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/.go/bin/dlv") || FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/go/bin/dlv")
            || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/dlv")
    }

    static func goProgram() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dap-go-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "module example.com/hello\n\ngo 1.21\n".write(to: folder.appending(path: "go.mod"), atomically: true, encoding: .utf8)
        try """
        package main

        import "fmt"

        func main() {
        \tgreeting := "hello"
        \tcount := 3
        \tfmt.Println(greeting, count)
        }
        """.write(to: folder.appending(path: "main.go"), atomically: true, encoding: .utf8)
        return folder
    }

    @Test(.enabled(if: hasDelve), .timeLimit(.minutes(2)))
    func goStopsAtABreakpoint() async throws {
        let folder = try Self.goProgram()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.path(percentEncoded: false)
        // Breakpoints go by the path dlv reports, the real one (/private/var for /var).
        let file = String(cString: realpath(path, nil)) + "/main.go"
        try await Self.stopsAtLine8(DebugConfiguration(name: "Go", type: "go", request: "launch", arguments: .object(["program": .string(path)]), workspace: path), host: LocalHost(), file: file)
    }

    /// The same over SSH, when `SSH_LIVE_HOST` names a host with Go and Delve.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"] != nil), .timeLimit(.minutes(3)))
    func goOverSSH() async throws {
        let host = SSHHost(host: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"]!)
        let folder = "/tmp/dap-go-\(UUID().uuidString.prefix(8))"
        let local = try Self.goProgram()
        defer { try? FileManager.default.removeItem(at: local) }
        for name in ["go.mod", "main.go"] {
            try await host.write(Data(contentsOf: local.appending(path: name)), to: "\(folder)/\(name)")
        }
        try await Self.stopsAtLine8(DebugConfiguration(name: "Go", type: "go", request: "launch", arguments: .object(["program": .string(folder)]), workspace: folder), host: host, file: "\(folder)/main.go")
        _ = try await host.run("rm -rf \(folder)", in: "/tmp", timeout: .seconds(20))
    }

    static func stopsAtLine8(_ configuration: DebugConfiguration, host: any ProjectHost, file: String) async throws {
        let session = try await DebugSession.start(configuration, on: host, onMac: host is LocalHost, breakpoints: [file: [8]])
        var stoppedThread: Int?
        var output = ""
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped" {
                stoppedThread = event.body["threadId"]?.numberValue.map(Int.init)
                break
            }
            if event.name == "terminated" { break }
        }
        let thread = try #require(stoppedThread, "never stopped: \(output)")
        let frames = try await session.stackTrace(thread: thread)
        let top = try #require(frames.first)
        #expect(top.line == 8)
        #expect(top.path?.hasSuffix("main.go") == true)
        let scopes = try await session.scopes(frame: top.id)
        let locals = try await session.variables(try #require(scopes.first).reference)
        #expect(locals.contains { $0.name == "greeting" && $0.value.contains("hello") })
        #expect(locals.contains { $0.name == "count" && $0.value == "3" })
        #expect(try await session.evaluate("count + 1", frame: top.id) == "4")
        try await session.step(.continue, thread: thread)
        var ended = false
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "terminated" || event.name == "exited" { ended = true; break }
        }
        #expect(ended)
        #expect(output.contains("hello 3"))
        await session.stop()
    }
}

@Suite struct EntryDebugTests {
    @Test func goTestEntry() throws {
        let entry = EntryPoint(line: 3, kind: .test, name: "TestParse", language: .go)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: "/w/x", file: "x_test.go"))
        #expect(configuration.arguments["mode"] == .string("test"))
        #expect(configuration.arguments["args"]?.arrayValue?.count == 3)
        #expect(try DebugAdapters.start(for: configuration, onMac: true) == .server(command: "dlv dap --listen=127.0.0.1:0"))
    }
}

/// t.project's way, over SSH: a Go service in a container on `DOCKER_SSH_LIVE_HOST` runs under headless dlv
/// (`dlv exec --headless --accept-multiclient --continue`), its port published on the host's 127.0.0.1; AI Studio
/// attaches with `mode: remote` and `substitutePath`, stops at a breakpoint set on the host's copy of the
/// source, and leaves the service running when it disconnects.
@Suite(.serialized) struct LiveContainerAttachTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKER_SSH_LIVE_HOST"] != nil), .timeLimit(.minutes(10)))
    func attachesToAServiceInAContainer() async throws {
        let host = SSHHost(host: ProcessInfo.processInfo.environment["DOCKER_SSH_LIVE_HOST"]!)
        let tag = "ais-dap-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = "/tmp/\(tag)"
        let files: [String: String] = [
            "go.mod": "module example.com/svc\n\ngo 1.22\n",
            "main.go": """
            package main

            import (
            \t"fmt"
            \t"time"
            )

            func work(tick int) int {
            \tdoubled := tick * 2
            \treturn doubled
            }

            func main() {
            \tfor tick := 0; ; tick++ {
            \t\tfmt.Println("tick", work(tick))
            \t\ttime.Sleep(200 * time.Millisecond)
            \t}
            }
            """,
            "Dockerfile": """
            FROM golang:1.26-alpine
            RUN go install github.com/go-delve/delve/cmd/dlv@v1.27.2
            WORKDIR /app/src/svc
            COPY . .
            RUN go build -gcflags='all=-N -l' -o /app/bin/svc .
            CMD ["/go/bin/dlv", "exec", "/app/bin/svc", "--headless", "--listen=:40000", "--accept-multiclient", "--continue", "--only-same-user=false"]
            """,
        ]
        for (name, text) in files { try await host.write(Data(text.utf8), to: "\(folder)/\(name)") }
        let up = try await host.run(
            "docker build -q -t \(tag) . && docker run -d --name \(tag) -p 127.0.0.1:40077:40000 --cap-add SYS_PTRACE --security-opt seccomp=unconfined \(tag) && sleep 3",
            in: folder, timeout: .seconds(480)
        )
        #expect(up.status == 0, "\(up.output)")
        defer {
            Task { _ = try? await host.run("docker rm -f \(tag); docker rmi -f \(tag); rm -rf \(folder)", in: "/tmp", timeout: .seconds(120)) }
        }
        let launch = """
        {"configurations": [{
          "name": "Debug: svc", "type": "go", "debugAdapter": "dlv-dap", "request": "attach", "mode": "remote",
          "host": "127.0.0.1", "port": 40077,
          "substitutePath": [{ "from": "${workspaceFolder}", "to": "/app/src/svc" }]
        }]}
        """
        let configuration = try #require(LaunchConfigurations.parse(launch, workspace: folder).configurations.first)
        let session = try await DebugSession.start(configuration, on: host, onMac: false, breakpoints: ["\(folder)/main.go": [9]])
        var thread: Int?
        for await event in session.events {
            if event.name == "stopped" { thread = event.body["threadId"]?.numberValue.map(Int.init); break }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread)
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.path == "\(folder)/main.go")
        #expect(top.line == 9)
        let locals = try await session.variables(try #require(try await session.scopes(frame: top.id).first).reference)
        #expect(locals.contains { $0.name == "tick" })
        _ = try await session.setBreakpoints("\(folder)/main.go", lines: [])
        try await session.step(.continue, thread: stopped)
        await session.stop()
        // Attached, not launched: the service keeps running after the debugger leaves.
        try await Task.sleep(for: .seconds(1))
        let running = try await host.run("docker inspect -f '{{.State.Running}}' \(tag)", in: "/tmp", timeout: .seconds(30))
        #expect(running.output.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
        _ = try await host.run("docker rm -f \(tag); docker rmi -f \(tag); rm -rf \(folder)", in: "/tmp", timeout: .seconds(120))
    }
}

/// In a Docker Sandbox named by `SANDBOX_LIVE_NAME` with debugpy, its workspace at `SANDBOX_LIVE_FOLDER`: the
/// adapter runs inside through `sbx exec -i`, and a Python program stops at a breakpoint.
@Suite(.serialized) struct LiveSandboxDebugTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(3)))
    func pythonStopsInTheSandbox() async throws {
        let environment = ProcessInfo.processInfo.environment
        let host = SandboxHost(name: environment["SANDBOX_LIVE_NAME"]!)
        let folder = environment["SANDBOX_LIVE_FOLDER"]!
        let file = "\(folder)/ais_debug_check.py"
        try await host.write(Data("def total(prices):\n    result = sum(prices)\n    return result\n\nprint('total', total([3, 4]))\n".utf8), to: file)
        let configuration = DebugConfiguration(
            name: "Python", type: "python", request: "launch",
            arguments: .object(["program": .string(file), "cwd": .string(folder), "console": .string("internalConsole")]), workspace: folder
        )
        let session = try await DebugSession.start(configuration, on: host, onMac: false, breakpoints: [file: [3]])
        var thread: Int?
        var output = ""
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped" { thread = event.body["threadId"]?.numberValue.map(Int.init); break }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread, "never stopped: \(output)")
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == 3)
        let locals = try await session.variables(try #require(try await session.scopes(frame: top.id).first).reference)
        #expect(locals.contains { $0.name == "result" && $0.value == "7" })
        #expect(try await session.evaluate("result * 2", frame: top.id) == "14")
        try await session.step(.continue, thread: stopped)
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "terminated" { break }
        }
        #expect(output.contains("total 7"))
        await session.stop()
        _ = try await host.run("rm -f \(file)", in: folder, timeout: .seconds(30))
    }

    /// Attaching to a program that waits under debugpy on a port inside the sandbox, through the relay there —
    /// as t.project's compat service is joined.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(3)))
    func pythonAttachesThroughTheRelay() async throws {
        let environment = ProcessInfo.processInfo.environment
        let host = SandboxHost(name: environment["SANDBOX_LIVE_NAME"]!)
        let folder = environment["SANDBOX_LIVE_FOLDER"]!
        let file = "\(folder)/ais_attach_check.py"
        try await host.write(Data("import time\n\nfor tick in range(600):\n    value = tick * 3\n    time.sleep(0.1)\n".utf8), to: file)
        let program = host.start("python3 -m debugpy --listen 127.0.0.1:5679 --wait-for-client \(file)", in: folder)
        defer { program.stop() }
        try await Task.sleep(for: .seconds(2))
        let configuration = DebugConfiguration(
            name: "Attach", type: "python", request: "attach",
            arguments: .object(["connect": .object(["host": .string("127.0.0.1"), "port": .number(5679)])]), workspace: folder
        )
        let session = try await DebugSession.start(configuration, on: host, onMac: false, breakpoints: [file: [5]])
        var thread: Int?
        for await event in session.events {
            if event.name == "stopped" { thread = event.body["threadId"]?.numberValue.map(Int.init); break }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread)
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == 5)
        #expect(try await session.evaluate("value == tick * 3", frame: top.id) == "True")
        await session.stop()
        _ = try await host.run("pkill -f ais_attach_check.py; rm -f \(file)", in: folder, timeout: .seconds(30))
    }
}

/// Other languages on this Mac with what is already here: LLDB from Xcode (C, and so C++, Swift and Rust),
/// and Dart's adapter from Flutter. Each stops at a breakpoint and shows a local.
@Suite(.serialized) struct LiveOtherLanguagesTests {
    static func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "dap-lang-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return String(cString: realpath(url.path(percentEncoded: false), nil))
    }

    static func stops(_ configuration: DebugConfiguration, file: String, line: Int, local: String) async throws {
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [file: [line]])
        var thread: Int?
        var output = ""
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            // Dart pauses at the start on its own and goes on; the breakpoint's stop is the one wanted.
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" {
                thread = event.body["threadId"]?.numberValue.map(Int.init)
                break
            }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread, "never stopped: \(output)")
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == line)
        let scopes = try await session.scopes(frame: top.id)
        var names: [String] = []
        for scope in scopes.prefix(2) { names += try await session.variables(scope.reference).map(\.name) }
        #expect(names.contains(local), "locals: \(names)")
        await session.stop()
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/clang")), .timeLimit(.minutes(2)))
    func cWithLLDB() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "#include <stdio.h>\n\nint main(void) {\n    int count = 3;\n    printf(\"%d\\n\", count);\n    return 0;\n}\n".write(toFile: folder + "/main.c", atomically: true, encoding: .utf8)
        let build = try await LocalHost().run("clang -g -O0 main.c -o main", in: folder, timeout: .seconds(60))
        #expect(build.status == 0, "\(build.output)")
        let configuration = DebugConfiguration(name: "C", type: "lldb", request: "launch", arguments: .object(["program": .string(folder + "/main"), "cwd": .string(folder)]), workspace: folder)
        try await Self.stops(configuration, file: folder + "/main.c", line: 5, local: "count")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/flutter")), .timeLimit(.minutes(3)))
    func dartWithItsAdapter() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "void main() {\n  final count = 3;\n  print('count $count');\n}\n".write(toFile: folder + "/main.dart", atomically: true, encoding: .utf8)
        let configuration = DebugConfiguration(name: "Dart", type: "dart", request: "launch", arguments: .object(["program": .string(folder + "/main.dart"), "cwd": .string(folder)]), workspace: folder)
        try await Self.stops(configuration, file: folder + "/main.dart", line: 3, local: "count")
    }

    /// The editor's Debug over a Dart package's `bin/main.dart`: from its package root, through the adapter the
    /// pubspec chooses.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/flutter")), .timeLimit(.minutes(3)))
    func dartEntryPoint() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder + "/bin", withIntermediateDirectories: true)
        try "name: demo\nenvironment:\n  sdk: ^3.0.0\n".write(toFile: folder + "/pubspec.yaml", atomically: true, encoding: .utf8)
        try "void main() {\n  final count = 3;\n  print('count $count');\n}\n".write(toFile: folder + "/bin/main.dart", atomically: true, encoding: .utf8)
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .dart)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder + "/bin", file: "main.dart"))
        #expect(configuration.folder == folder && configuration.arguments["program"]?.stringValue == "bin/main.dart")
        try await Self.stops(configuration, file: folder + "/bin/main.dart", line: 3, local: "count")
    }

    /// The editor's Debug over one Flutter test: Flutter's adapter in its test mode stops inside that test.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/flutter")), .timeLimit(.minutes(3)))
    func flutterTestEntryPoint() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder + "/test", withIntermediateDirectories: true)
        try "name: demo\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  flutter:\n    sdk: flutter\ndev_dependencies:\n  flutter_test:\n    sdk: flutter\n"
            .write(toFile: folder + "/pubspec.yaml", atomically: true, encoding: .utf8)
        let text = "import 'package:flutter_test/flutter_test.dart';\n\nvoid main() {\n  test('counts', () {\n    final count = 3;\n    expect(count, 3);\n  });\n}\n"
        try text.write(toFile: folder + "/test/count_test.dart", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "count_test.dart", text: text).first { $0.name == "counts" })
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder + "/test", file: "count_test.dart"))
        #expect(try DebugAdapters.start(for: configuration, onMac: true) == .stdio(command: DebugAdapters.dartAdapter(configuration.arguments)))
        try await Self.stops(configuration, file: folder + "/test/count_test.dart", line: 6, local: "count")
    }
}

/// A real Flutter app on this Mac's desktop under Flutter's adapter, as the editor's Debug starts it: it starts,
/// takes a hot reload and a hot restart, and gives the VM service DevTools connects to. Slow (a macOS build), so
/// only with `STUDIO_FLUTTER_APP=1`.
@Suite struct FlutterAppDebugTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_FLUTTER_APP"] != nil), .timeLimit(.minutes(10)))
    func aFlutterAppHotReloads() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "flutter-app-\(UUID().uuidString)").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let created = try await LocalHost().run("flutter create --platforms=macos --empty --project-name probe app", in: parent, timeout: .seconds(300))
        #expect(created.status == 0, "\(created.output.suffix(800))")
        let root = parent + "/app"
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .dart)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: root + "/lib", file: "main.dart"))
            .on(flutterDevice: DebugConfiguration.defaultFlutterDevice(packageRoot: root))
        #expect(configuration.arguments["deviceId"]?.stringValue == "macos")

        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [:])
        var serviceURI: String?
        var started = false
        var console = ""
        for await event in session.events {
            if event.name == "output" { console += event.body["output"]?.stringValue ?? "" }
            if event.name == "dart.debuggerUris" { serviceURI = event.body["vmServiceUri"]?.stringValue }
            if event.name == "flutter.appStarted" { started = true }
            if event.name == "terminated" { break }
            if started && serviceURI != nil { break }
        }
        #expect(started, "\(console.suffix(1500))")
        #expect(serviceURI?.hasPrefix("ws://") == true || serviceURI?.hasPrefix("http://") == true)
        try await session.custom("hotReload")
        try await session.custom("hotRestart")
        await session.stop()
    }
}
