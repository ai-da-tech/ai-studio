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
        #expect(try DebugAdapters.start(for: configurations[3], onMac: true) == .stdio(command: "xcrun lldb-dap"))
        #expect(try DebugAdapters.start(for: configurations[3], onMac: false) == .stdio(command: "lldb-dap"))
        #expect(throws: DAPError.self) { try DebugAdapters.start(for: configurations[4], onMac: true) }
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
