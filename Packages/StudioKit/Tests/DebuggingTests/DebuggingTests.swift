import AgentKit
@testable import Debugging
import Running
import Environments
import Foundation
import Testing

@Suite struct LaunchJSONTests {
    @Test func silentAdapterTimesOut() async throws {
        let (events, sink) = AsyncStream.makeStream(of: RunEvent.self)
        defer { sink.finish() }
        await #expect(throws: DAPError.self) {
            _ = try await DebugSession.startupOutput(events, timeout: .milliseconds(20)) { _ in false }
        }
    }

    @Test func splitReadinessMarker() async throws {
        let (events, sink) = AsyncStream.makeStream(of: RunEvent.self)
        defer { sink.finish() }
        sink.yield(.output("rea"))
        sink.yield(.output("dy"))
        let text = try await DebugSession.startupOutput(events, timeout: .seconds(2)) { $0.contains("ready") }
        #expect(text == "ready")
    }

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
    @Test func verboseBurstKeepsStopAndPartialNextEvent() {
        var framer = DAPFramer()
        func frame(_ event: String) -> String {
            let body = #"{"type":"event","event":"\#(event)"}"#
            return "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        }
        let next = frame("continued")
        let burst = String(repeating: frame("output"), count: 5000) + frame("stopped") + next.prefix(8)
        let messages = framer.append(Data(burst.utf8))
        #expect(messages.count == 5001)
        #expect(messages.last?["event"]?.stringValue == "stopped")
        let tail = String(next.dropFirst(8)) + "Content-Length: -1\r\n\r\n" + frame("terminated")
        #expect(framer.append(Data(tail.utf8)).compactMap { $0["event"]?.stringValue } == ["continued", "terminated"])
    }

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

    /// A Go program is debugged from its module root, where Run starts it too and where it finds its config.
    @Test func goMainRunsFromTheModuleRoot() throws {
        let entry = EntryPoint(line: 20, kind: .main, name: "main", language: .go)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: "/w/svc/cmd/server", file: "main.go"))
        #expect(configuration.arguments["program"] == .string("/w/svc/cmd/server"))
        #expect(configuration.prepare?.contains("go env GOMOD") == true)
        let filled = configuration.filled(fromPrepared: "@ai-studio:root=/w/svc\n")
        #expect(filled.arguments["cwd"] == .string("/w/svc"))
    }

    /// Where LLDB's server can't start programs, a Swift program runs under gdbserver and Swift's lldb-dap joins it.
    @Test func swiftUnderGDBServer() throws {
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .swift)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: "/w/Sources/App", file: "main.swift"))
        #expect(configuration.isSwift)
        let launched = configuration.with(arguments: .object((configuration.arguments.objectValue ?? [:]).merging([
            "args": .array([.string("--name"), .string("it's")]), "env": .object(["MODE": .string("dev")]),
        ]) { $1 }))
        let joined = launched.underGDBServer()
        #expect(joined.request == "attach" && joined.type == "swift")
        #expect(joined.arguments["attachCommands"] == .array([.string("gdb-remote 127.0.0.1:${prepared:port}")]))
        #expect(joined.arguments["args"] == nil && joined.arguments["env"] == nil)
        let background = try #require(joined.background)
        #expect(background.contains("env 'MODE=dev' gdbserver --once 127.0.0.1:$port"))
        #expect(background.contains("'--name' 'it'\\''s'"))
        #expect(joined.filled(fromPrepared: "@ai-studio:port=41234\n").arguments["attachCommands"] == .array([.string("gdb-remote 127.0.0.1:41234")]))
        #expect(try DebugAdapters.start(for: joined, onMac: false) == .stdio(command: DebugAdapters.swiftLLDBDAP))
        // A C program isn't Swift: it goes to GDB as before.
        let c = try #require(DebugConfiguration.entry(EntryPoint(line: 1, kind: .main, name: "main", language: .c), folder: "/w", file: "main.c"))
        #expect(!c.isSwift)
    }
}

/// t.project's way, over SSH: a Go service in a container on `DOCKER_SSH_LIVE_HOST` runs under headless dlv
/// (`dlv exec --headless --accept-multiclient --continue`), its port published on the host's 127.0.0.1; AI Studio
/// attaches with `mode: remote` and `substitutePath`, stops at a breakpoint set on the host's copy of the
/// source, and leaves the service running when it disconnects.
@Suite(.serialized) struct LiveContainerAttachTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKER_SSH_LIVE_HOST"] != nil), .timeLimit(.minutes(10)))
    func attachesToAServiceInAContainer() async throws {
        try await checkAttach(on: SSHHost(host: ProcessInfo.processInfo.environment["DOCKER_SSH_LIVE_HOST"]!))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"] != nil), .timeLimit(.minutes(10)))
    func attachesToGoInsideDockerSandbox() async throws {
        let name = try #require(ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"])
        let keepAlive = SandboxKeepAlive.shared
        keepAlive.hold(name)
        defer { keepAlive.release(name) }
        try await checkAttach(on: SandboxHost(name: name))
    }

    private func checkAttach(on host: any ProjectHost) async throws {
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
        let down = host is SandboxHost ? "docker compose -f \(folder)/compose.yaml down; " : ""
        let cleanup = down + "docker rm -f \(tag) \(tag)-peer; docker rmi -f \(tag); rm -rf \(folder)"
        do {
            try await runProbe(on: host, files: files, folder: folder, tag: tag)
        } catch {
            _ = try? await host.run(cleanup, in: "/tmp", timeout: .seconds(120))
            throw error
        }
        _ = try await host.run(cleanup, in: "/tmp", timeout: .seconds(120))
    }

    private func runProbe(on host: any ProjectHost, files: [String: String], folder: String, tag: String) async throws {
        for (name, text) in files { try await host.write(Data(text.utf8), to: "\(folder)/\(name)") }
        let launchService: String
        if host is SandboxHost {
            let compose = """
            services:
              svc:
                image: \(tag)
                container_name: \(tag)
                ports: ["127.0.0.1::40000"]
                cap_add: [SYS_PTRACE]
                security_opt: [seccomp=unconfined]
                stop_grace_period: 1s
            """
            try await host.write(Data(compose.utf8), to: "\(folder)/compose.yaml")
            launchService = "docker compose up -d"
        } else {
            launchService = "docker run -d --name \(tag) -p 127.0.0.1::40000 --cap-add SYS_PTRACE --security-opt seccomp=unconfined \(tag)"
        }
        let up = try await host.run(
            "docker build -q -t \(tag) . && \(launchService) && sleep 3 && docker port \(tag) 40000/tcp",
            in: folder, timeout: .seconds(480)
        )
        try #require(up.status == 0, "\(up.output)")
        let endpoint = try #require(up.output.split(whereSeparator: \.isNewline).last)
        let port = try #require(Int(endpoint.split(separator: ":").last ?? ""), "\(up.output)")
        let launch = """
        {"configurations": [{
          "name": "Debug: svc", "type": "go", "debugAdapter": "dlv-dap", "request": "attach", "mode": "remote",
          "host": "127.0.0.1", "port": \(port),
          "substitutePath": [{ "from": "${workspaceFolder}", "to": "/app/src/svc" }]
        }]}
        """
        let configuration = try #require(LaunchConfigurations.parse(launch, workspace: folder).configurations.first)
        try await stopAndResume(configuration, on: host, folder: folder)
        // Reattach to the same process after a clean detach.
        try await stopAndResume(configuration, on: host, folder: folder)
        if host is SandboxHost {
            let second = try await host.run(
                "docker run -d --name \(tag)-peer -p 127.0.0.1::40000 --cap-add SYS_PTRACE --security-opt seccomp=unconfined \(tag) && docker port \(tag)-peer 40000/tcp",
                in: folder, timeout: .seconds(30))
            try #require(second.status == 0, "\(second.output)")
            let peerPort = try #require(Int(second.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last ?? ""))
            let peerJSON = launch.replacingOccurrences(of: "Debug: svc", with: "Debug: peer")
                .replacingOccurrences(of: "\"port\": \(port)", with: "\"port\": \(peerPort)")
            let peer = try #require(LaunchConfigurations.parse(peerJSON, workspace: folder).configurations.first)
            try await Self.checkRestart(configuration, peer: peer, host: host, folder: folder, tag: tag)
        }
        // Attached, not launched: the service keeps running after the debugger leaves.
        try await Task.sleep(for: .seconds(1))
        let running = try await host.run("docker inspect -f '{{.State.Running}}' \(tag)", in: "/tmp", timeout: .seconds(30))
        #expect(running.output.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }

    @MainActor private static func checkRestart(_ configuration: DebugConfiguration, peer: DebugConfiguration,
                                                host: any ProjectHost, folder: String, tag: String) async throws {
        let run = DebugRun(configuration: configuration, name: configuration.name)
        let other = DebugRun(configuration: peer, name: peer.name)
        defer { run.stop(); other.stop() }
        func waitForStop(_ target: DebugRun, count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(35)
            while target.isLive, ContinuousClock.now < deadline {
                if target.stops >= count, target.isStopped, target.selectedFrame?.line == 9 { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw HostFailure("No stop in \(target.name): \(target.state) \(target.console)")
        }
        let file = "\(folder)/main.go"
        run.reconnectOnLoss = true
        run.start(on: host, breakpoints: [file: [SourceBreakpoint(line: 9, condition: "tick % 2 == 0")]], exceptions: nil)
        other.start(on: host, breakpoints: [file: [SourceBreakpoint(line: 9)]], exceptions: nil)
        try await waitForStop(run, count: 1)
        try await waitForStop(other, count: 1)
        let peerTick = try await other.evaluateForAgent("tick")
        let restart = try await host.run("docker restart -t 0 \(tag)", in: folder, timeout: .seconds(30))
        try #require(restart.status == 0, "\(restart.output)")
        try await waitForStop(run, count: 2)
        #expect(try await run.evaluateForAgent("tick % 2") == "0")
        let recreate = try await host.run("docker compose up -d --force-recreate svc", in: folder, timeout: .seconds(40))
        try #require(recreate.status == 0, "\(recreate.output)")
        try await waitForStop(run, count: 3)
        #expect(try await run.evaluateForAgent("tick % 2") == "0")
        #expect(other.stops == 1 && other.isStopped)
        #expect(try await other.evaluateForAgent("tick") == peerTick)
        run.stop()
        other.stop()
        await run.stopping?.value
        await other.stopping?.value
        #expect(!run.isLive && !other.isLive)
        // A running container may still have its process paused in Delve.
        for name in [tag, tag + "-peer"] {
            let ticks = try await host.run(
                "docker logs --tail 1 \(name) 2>/dev/null; sleep 1; docker logs --tail 1 \(name) 2>/dev/null",
                in: folder, timeout: .seconds(15))
            let lines = ticks.output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("tick ") }
            #expect(lines.count == 2 && lines.first != lines.last, "\(name) did not resume: \(ticks.output)")
        }
    }

    private func stopAndResume(_ configuration: DebugConfiguration, on host: any ProjectHost, folder: String) async throws {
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
    }
}

/// In a Docker Sandbox named by `SANDBOX_LIVE_NAME` with debugpy, its workspace at `SANDBOX_LIVE_FOLDER`: the
/// adapter runs inside through `sbx exec -i`, and a Python program stops at a breakpoint.
@Suite(.serialized) struct LiveSandboxDebugTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"] != nil), .timeLimit(.minutes(3)))
    @MainActor func pythonReconnectsAfterComposeRecreation() async throws {
        let host = SandboxHost(name: try #require(ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"]))
        let folder = "/tmp/reconnect-\(UUID().uuidString.lowercased())"
        let file = folder + "/service.py"
        let compose = """
        services:
          python:
            image: python:3.12-slim
            volumes: ["\(folder):\(folder):ro"]
            environment:
              PYTHONPATH: "\(folder)/packages"
            command: ["python", "-m", "debugpy", "--listen", "0.0.0.0:5678", "--wait-for-client", "\(file)"]
            ports: ["127.0.0.1::5678"]
        """
        try await host.write(Data(compose.utf8), to: folder + "/compose.yaml")
        try await host.write(Data("import time\nfor tick in range(600):\n    time.sleep(0.1)\n".utf8), to: file)
        let cleanup = "docker compose down -t 0; rm -rf \(folder)"
        do {
            let start = try await host.run("""
                mkdir packages && cp -R "$(python3 -m site --user-site)/debugpy" packages/ &&
                docker compose up -d && docker compose port python 5678
                """, in: folder, timeout: .seconds(90))
            try #require(start.status == 0, "\(start.output)")
            let port = try #require(Int(start.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last ?? ""))
            let config = DebugConfiguration(name: "Python", type: "python", request: "attach",
                arguments: .object(["connect": .object(["host": .string("127.0.0.1"), "port": .number(Double(port))])]), workspace: folder)
            try await Task.sleep(for: .seconds(2))
            let run = DebugRun(configuration: config, name: config.name)
            defer { run.stop() }
            run.reconnectOnLoss = true
            run.start(on: host, breakpoints: [file: [SourceBreakpoint(line: 3)]], exceptions: nil)
            for count in 1...2 {
                let deadline = ContinuousClock.now + .seconds(35)
                while run.isLive, ContinuousClock.now < deadline {
                    if run.stops >= count && run.selectedFrame?.line == 3 { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try #require(run.stops >= count && run.selectedFrame?.line == 3, "\(run.state) \(run.console)")
                if count == 1 {
                    let result = try await host.run("docker compose up -d --force-recreate -t 0", in: folder, timeout: .seconds(30))
                    try #require(result.status == 0, "\(result.output)")
                }
            }
            run.stop()
            await run.stopping?.value
        } catch {
            _ = try? await host.run(cleanup, in: folder, timeout: .seconds(30))
            throw error
        }
        _ = try await host.run(cleanup, in: folder, timeout: .seconds(30))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"] != nil), .timeLimit(.minutes(3)))
    func pythonStopsInTheSandbox() async throws {
        let environment = ProcessInfo.processInfo.environment
        let host = SandboxHost(name: environment["SANDBOX_LIVE_NAME"]!)
        let folder = environment["SANDBOX_LIVE_FOLDER"]!
        let file = "\(folder)/ais_debug_\(UUID().uuidString).py"
        try await host.write(Data("def total(prices):\n    result = sum(prices)\n    result += 1\n    return result\n\ntotal([1])\nprint('total', total([3, 4]))\n".utf8), to: file)
        let configuration = DebugConfiguration(
            name: "Python", type: "python", request: "launch",
            arguments: .object(["program": .string(file), "cwd": .string(folder), "console": .string("internalConsole")]), workspace: folder
        )
        let session = try await DebugSession.start(configuration, on: host, onMac: false, sourceBreakpoints: [file: [
            SourceBreakpoint(line: 2, logMessage: "prices={prices}"),
            SourceBreakpoint(line: 3, condition: "result == 7")
        ]])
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
        let scope = try #require(try await session.scopes(frame: top.id).first)
        let locals = try await session.variables(scope.reference)
        #expect(locals.contains { $0.name == "result" && $0.value == "7" })
        #expect(try await session.evaluate("result * 2", frame: top.id) == "14")
        #expect(try await session.setVariable("result", to: "40", in: scope.reference) == "40")
        try await session.step(.next, thread: stopped)
        var next: Int?
        for await event in session.events {
            if event.name == "stopped" { next = event.body["threadId"]?.intValue; break }
            if event.name == "terminated" { break }
        }
        let stepped = try #require(next)
        let frame = try #require(try await session.stackTrace(thread: stepped).first)
        #expect(frame.line == 4)
        #expect(try await session.evaluate("result", frame: frame.id) == "41")
        try await session.step(.continue, thread: stepped)
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "terminated" { break }
        }
        #expect(output.contains("prices=[1]") && output.contains("prices=[3, 4]"), "\(output)")
        #expect(output.contains("total 41"))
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
        let suffix = UUID().uuidString
        let file = "\(folder)/ais_attach_\(suffix).py"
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
        program.stop()
        let ended = try await host.run(
            "for i in 1 2 3 4 5; do pgrep -f '[a]is_attach_\(suffix).py' >/dev/null || exit 0; sleep 1; done; exit 1",
            in: folder, timeout: .seconds(15))
        #expect(ended.status == 0, "The attached test program outlived Stop")
        _ = try await host.run("rm -f \(file)", in: folder, timeout: .seconds(30))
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

/// A Flutter web app under Flutter's adapter, in a Chrome without a window: it reports its progress,
/// gives DevTools its VM service, and on Stop `flutter run` ends with it rather than being left behind. With
/// `STUDIO_FLUTTER_APP=1`.
@Suite struct FlutterWebDebugTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_FLUTTER_APP"] != nil), .timeLimit(.minutes(8)))
    func aFlutterWebAppStopsWithFlutterRun() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "flutter-web-\(UUID().uuidString)").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let created = try await LocalHost().run("flutter create --platforms=web --empty --project-name probe app", in: parent, timeout: .seconds(300))
        #expect(created.status == 0, "\(created.output.suffix(800))")
        let root = parent + "/app"
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .dart)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: root + "/lib", file: "main.dart"))
            .on(flutterDevice: "chrome").withToolArgs(["--web-browser-flag=--headless=new"]).verbose()
        #expect(configuration.arguments["toolArgs"]?.arrayValue?.contains(.string("--verbose")) == true)

        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [:])
        var names: [String] = []
        var serviceURI: String?
        var started = false
        var console = ""
        for await event in session.events {
            names.append(event.name)
            if event.name == "output" { console += event.body["output"]?.stringValue ?? "" }
            if event.name == "dart.debuggerUris" { serviceURI = event.body["vmServiceUri"]?.stringValue }
            if event.name == "flutter.appStarted" { started = true }
            if event.name == "terminated" { break }
            if started && serviceURI != nil { break }
        }
        print("events:", Set(names).sorted().joined(separator: ", "))
        print("progress:", names.filter { $0.hasPrefix("progress") }.count, "verbose lines:", console.split(separator: "\n").count)
        #expect(started, "\(console.suffix(3000))")
        #expect(serviceURI != nil, "no VM service for DevTools")
        #expect(try await Self.flutterRuns(in: root))
        await session.stop()
        try await Task.sleep(for: .seconds(2))
        #expect(try await !Self.flutterRuns(in: root), "flutter run outlived Stop")
        // Its Chrome, the one without a window, goes too.
        let chrome = try await LocalHost().run("pgrep -f 'flutter_tools_chrome_device.*headless=new' | wc -l", in: root, timeout: .seconds(10))
        #expect(chrome.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "Chrome outlived Stop")
    }

    /// A real project (`STUDIO_FLUTTER_PROJECT=<folder>`) debugged in a Chrome without a window, DevTools started on
    /// its VM service as the debug bar starts them, then Stop: no dart or flutter process of the session is left.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_FLUTTER_PROJECT"] != nil), .timeLimit(.minutes(10)))
    func aProjectLeavesNoDartBehind() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["STUDIO_FLUTTER_PROJECT"])
        let before = try await Self.dartProcesses()
        let entry = EntryPoint(line: 1, kind: .main, name: "main", language: .dart)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: root + "/lib", file: "main.dart"))
            .on(flutterDevice: "chrome").withToolArgs(["--web-browser-flag=--headless=new"])
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [:])
        var serviceURI: String?
        var started = false
        var console = ""
        for await event in session.events {
            if event.name == "output" { console += event.body["output"]?.stringValue ?? "" }
            if event.name == "dart.debuggerUris" { serviceURI = event.body["vmServiceUri"]?.stringValue }
            if event.name == "flutter.appStarted" { started = true }
            if event.name == "terminated" || (started && serviceURI != nil) { break }
        }
        #expect(started, "\(console.suffix(3000))")
        let uri = try #require(serviceURI, "no VM service")
        let running = try await Self.dartProcesses().subtracting(before)
        print("while running:", running.count, "new dart/flutter processes")

        // DevTools as the debug bar starts them, and their page for the program.
        let devTools = Process()
        devTools.executableURL = URL(filePath: "/bin/zsh")
        devTools.arguments = ["-lc", "exec dart devtools --machine --no-launch-browser --port=0"]
        let pipe = Pipe()
        devTools.standardOutput = pipe
        devTools.standardError = FileHandle.nullDevice
        try devTools.run()
        var port: Int?
        for try await line in pipe.fileHandleForReading.bytes.lines where line.contains("server.started") {
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            port = (json?["params"] as? [String: Any])?["port"] as? Int
            break
        }
        let devToolsPort = try #require(port, "DevTools didn't start")
        var page = URLComponents(string: "http://127.0.0.1:\(devToolsPort)/inspector")!
        page.queryItems = [URLQueryItem(name: "uri", value: uri)]
        let (_, response) = try await URLSession.shared.data(from: page.url!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        print("with DevTools:", try await Self.dartProcesses().subtracting(before).count, "new dart/flutter processes")

        await session.stop()
        ProcessTree.end(devTools)
        try await Task.sleep(for: .seconds(5))
        let left = try await Self.dartProcesses().subtracting(before)
        let named = try await LocalHost().run(left.isEmpty ? "true" : "ps -o pid,command -p \(left.map(String.init).joined(separator: ","))", in: root, timeout: .seconds(10))
        #expect(left.isEmpty, "left running: \(named.output)")
    }

    /// Every dart, flutter and Chrome-for-Flutter process on this Mac, by pid.
    static func dartProcesses() async throws -> Set<Int32> {
        let found = try await LocalHost().run("pgrep -f 'dart|flutter' || true", in: "/", timeout: .seconds(10))
        return Set(found.output.split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) })
    }

    static func flutterRuns(in root: String) async throws -> Bool {
        let found = try await LocalHost().run("pgrep -f 'flutter_tools.snapshot run' | xargs -n1 -I{} sh -c 'lsof -a -p {} -d cwd -Fn 2>/dev/null' | grep -c 'flutter-web-' || true", in: root, timeout: .seconds(20))
        return (Int(found.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
    }
}

/// The editor's Debug for Python, C++ and Rust on this Mac's real tools: built where it must be, stopped at the
/// breakpoint, locals with their values as people read them.
@Suite(.serialized, .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's toolchains and speech models")) struct LiveEditorDebugTests {
    static func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "dap-editor-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return String(cString: realpath(url.path(percentEncoded: false), nil))
    }

    /// Stops at `line` and returns the locals of the top frame by name, with the output so far.
    static func locals(_ configuration: DebugConfiguration, file: String, line: Int) async throws -> (values: [String: String], output: String) {
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [file: [line]])
        var thread: Int?
        var output = ""
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" {
                thread = event.body["threadId"]?.intValue
                break
            }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread, "never stopped: \(output.suffix(3000))")
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == line, "stopped at \(top.line) in \(top.path ?? "?")")
        var values: [String: String] = [:]
        for scope in try await session.scopes(frame: top.id).prefix(2) {
            for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
        }
        await session.stop()
        return (values, output)
    }

    static func shell(_ command: String, in folder: String) async throws {
        let result = try await LocalHost().run(command, in: folder, timeout: .seconds(600))
        #expect(result.status == 0, "\(command): \(result.output.suffix(1500))")
    }

    @Test(.timeLimit(.minutes(5)))
    func pythonMainUnderTheProjectsPython() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "def greet(name):\n    message = 'hello ' + name\n    return message\n\nif __name__ == '__main__':\n    count = 3\n    print(greet('ann'), count)\n"
        try text.write(toFile: folder + "/app.py", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "app.py", text: text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "app.py"))
        let (values, _) = try await Self.locals(configuration, file: folder + "/app.py", line: 3)
        #expect(values["message"] == "'hello ann'", "\(values)")
    }

    @Test(.timeLimit(.minutes(8)))
    func aPytestTestInTheProjectsVenv() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await Self.shell("python3 -m venv .venv && .venv/bin/python -m pip install --quiet --disable-pip-version-check pytest", in: folder)
        let text = "class TestCart:\n    def test_total(self):\n        prices = [2, 3]\n        total = sum(prices)\n        assert total == 5\n"
        try text.write(toFile: folder + "/test_cart.py", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "test_cart.py", text: text).first)
        #expect(entry.name == "TestCart::test_total")
        let run = try #require(entry.runConfiguration(folder: folder, file: "test_cart.py"))
        let ran = try await LocalHost().run(run.command, in: folder, timeout: .seconds(120))
        #expect(ran.status == 0 && ran.output.contains("1 passed"), "\(ran.output)")
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "test_cart.py"))
        let (values, _) = try await Self.locals(configuration, file: folder + "/test_cart.py", line: 5)
        #expect(values["total"] == "5", "\(values)")
    }

    @Test(.timeLimit(.minutes(3)))
    func cPlusPlusIsBuiltThenDebugged() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "#include <iostream>\n#include <string>\n\nint main() {\n    std::string name = \"ann\";\n    int count = 3;\n    std::cout << name << count << std::endl;\n    return 0;\n}\n"
        try text.write(toFile: folder + "/main.cpp", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "main.cpp", text: text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "main.cpp"))
        let (values, _) = try await Self.locals(configuration, file: folder + "/main.cpp", line: 7)
        #expect(values["count"] == "3", "\(values)")
        #expect(values["name"]?.contains("ann") == true, "\(values)")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/cargo")), .timeLimit(.minutes(5)))
    func rustMainAndTestWithRustsFormatters() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await Self.shell("cargo init --quiet --name probe .", in: folder)
        let text = """
        fn label(count: usize) -> String {
            let name = String::from("ann");
            let items = vec![1, 2, 3];
            format!("{name} {count} {}", items.len())
        }

        fn main() {
            println!("{}", label(3));
        }

        #[cfg(test)]
        mod tests {
            #[test]
            fn labels() {
                let text = super::label(2);
                assert_eq!(text, "ann 2 3");
            }
        }

        """
        try text.write(toFile: folder + "/src/main.rs", atomically: true, encoding: .utf8)
        let found = EntryPoints.find(fileName: "main.rs", text: text)
        let main = try #require(found.first { $0.kind == .main })
        let (values, _) = try await Self.locals(try #require(DebugConfiguration.entry(main, folder: folder + "/src", file: "main.rs")), file: folder + "/src/main.rs", line: 4)
        #expect(values["name"]?.contains("ann") == true, "\(values)")
        #expect(values["items"]?.contains("size=3") == true || values["items"]?.contains("3") == true, "\(values)")

        let test = try #require(found.first { $0.kind == .test })
        let (inTest, _) = try await Self.locals(try #require(DebugConfiguration.entry(test, folder: folder + "/src", file: "main.rs")), file: folder + "/src/main.rs", line: 4)
        #expect(inTest["count"] == "2", "\(inTest)")
    }
}

extension LiveEditorDebugTests {
    @Test(.timeLimit(.minutes(8)))
    func swiftPackageMainAndALoneScript() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await Self.shell("swift package init --type executable --name Probe >/dev/null", in: folder)
        let text = "@main\nstruct Probe {\n    static func main() {\n        let name = \"ann\"\n        let count = 3\n        print(name, count)\n    }\n}\n"
        let sources = folder + "/Sources/Probe"
        try? FileManager.default.removeItem(atPath: sources + "/Probe.swift")
        try? FileManager.default.removeItem(atPath: sources + "/main.swift")
        try text.write(toFile: sources + "/App.swift", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "App.swift", text: text).first)
        #expect(entry.kind == .main && entry.language == .swift)
        let run = try #require(entry.runConfiguration(folder: sources, file: "App.swift"))
        let ran = try await LocalHost().run(run.command, in: sources, timeout: .seconds(600))
        #expect(ran.status == 0 && ran.output.contains("ann 3"), "\(ran.output.suffix(800))")
        let (values, _) = try await Self.locals(try #require(DebugConfiguration.entry(entry, folder: sources, file: "App.swift")), file: sources + "/App.swift", line: 6)
        #expect(values["name"]?.contains("ann") == true && values["count"] == "3", "\(values)")

        // A lone file: compiled with swiftc.
        let lone = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: lone) }
        let script = "let items = [1, 2, 3]\nlet total = items.reduce(0, +)\nprint(total)\n"
        try script.write(toFile: lone + "/main.swift", atomically: true, encoding: .utf8)
        let start = try #require(EntryPoints.find(fileName: "main.swift", text: script).first)
        let (top, _) = try await Self.locals(try #require(DebugConfiguration.entry(start, folder: lone, file: "main.swift")), file: lone + "/main.swift", line: 3)
        #expect(top["total"] == "6", "\(top)")
    }
}

extension LiveEditorDebugTests {
    /// JavaScript and TypeScript under the real js-debug, fetched into the cache the first time.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")), .timeLimit(.minutes(5)))
    func javaScriptAndTypeScriptUnderJSDebug() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "function greet(name) {\n  const message = 'hello ' + name;\n  return message;\n}\nconsole.log(greet('ann'));\n".write(toFile: folder + "/app.js", atomically: true, encoding: .utf8)
        let (js, jsOutput) = try await Self.locals(try #require(DebugConfiguration.script(folder + "/app.js")), file: folder + "/app.js", line: 3)
        #expect(js["message"]?.contains("hello ann") == true, "\(js) \(jsOutput.suffix(800))")

        try "function total(items: number[]): number {\n  const sum = items.reduce((a, b) => a + b, 0);\n  return sum;\n}\nconsole.log(total([1, 2, 3]));\n".write(toFile: folder + "/sum.ts", atomically: true, encoding: .utf8)
        let (ts, tsOutput) = try await Self.locals(try #require(DebugConfiguration.script(folder + "/sum.ts")), file: folder + "/sum.ts", line: 3)
        #expect(ts["sum"] == "6", "\(ts) \(tsOutput.suffix(800))")
    }
}

extension LiveEditorDebugTests {
    /// A C# program runs, and the debug build names its .dll for netcoredbg. netcoredbg itself runs only with
    /// `STUDIO_NETCOREDBG=1`, after its download has been allowed.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/dotnet")), .timeLimit(.minutes(8)))
    func cSharpRunsAndItsDebugBuildNamesTheProgram() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await Self.shell("dotnet new console -n Probe -o . --force >/dev/null", in: folder)
        let text = "var name = \"ann\";\nvar count = 3;\nConsole.WriteLine($\"{name} {count}\");\n"
        try text.write(toFile: folder + "/Program.cs", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "Program.cs", text: text).first)
        let run = try #require(entry.runConfiguration(folder: folder, file: "Program.cs"))
        let ran = try await LocalHost().run(run.command, in: folder, timeout: .seconds(600))
        #expect(ran.status == 0 && ran.output.contains("ann 3"), "\(ran.output.suffix(800))")

        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "Program.cs"))
        let built = try await LocalHost().run(try #require(configuration.prepare), in: folder, timeout: .seconds(600))
        #expect(built.status == 0, "\(built.output.suffix(800))")
        let filled = configuration.filled(fromPrepared: built.output)
        let program = try #require(filled.arguments["program"]?.stringValue)
        #expect(program.hasSuffix("/Probe.dll") && FileManager.default.fileExists(atPath: program), "\(program)")

        guard ProcessInfo.processInfo.environment["STUDIO_NETCOREDBG"] != nil else { return }
        let (values, output) = try await Self.locals(configuration, file: folder + "/Program.cs", line: 3)
        #expect(values["name"]?.contains("ann") == true && values["count"] == "3", "\(values) \(output.suffix(800))")
    }
}

/// The editor's Debug inside a sandbox made with AI Studio's kits (`kits/`), for each language named in
/// `STUDIO_KIT_LANGUAGES` (go, python, node, dotnet, rust, flutter, swift…) in the sandbox `STUDIO_KIT_SANDBOX`.
@Suite(.serialized, .disabled(if: ProcessInfo.processInfo.environment["STUDIO_CI"] != nil, "Needs this Mac's toolchains and speech models")) struct LiveKitDebugTests {
    struct Probe {
        let folder: String
        let file: String
        let files: [String: String]
        let setup: String?
        let line: Int
        let local: String
        let value: String
    }

    static let probes: [String: Probe] = [
        "go": Probe(folder: "/tmp/ais-kit/go", file: "main.go",
                    files: ["main.go": "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tcount := 3\n\tfmt.Println(\"hello\", count)\n}\n", "go.mod": "module probe\n\ngo 1.22\n"],
                    setup: nil, line: 7, local: "count", value: "3"),
        "python": Probe(folder: "/tmp/ais-kit/python", file: "app.py",
                        files: ["app.py": "def total(prices):\n    result = sum(prices)\n    return result\n\nif __name__ == '__main__':\n    print(total([3, 4]))\n"],
                        setup: nil, line: 3, local: "result", value: "7"),
        "node": Probe(folder: "/tmp/ais-kit/node", file: "sum.ts",
                      files: ["sum.ts": "function total(items: number[]): number {\n  const sum = items.reduce((a, b) => a + b, 0);\n  return sum;\n}\nconsole.log(total([1, 2, 3]));\n"],
                      setup: nil, line: 3, local: "sum", value: "6"),
        "dotnet": Probe(folder: "/tmp/ais-kit/dotnet", file: "Program.cs",
                        files: ["Program.cs": "var name = \"ann\";\nvar count = 3;\nConsole.WriteLine($\"{name} {count}\");\n"],
                        setup: "dotnet new console -n Probe -o . --force >/dev/null && printf 'var name = \"ann\";\\nvar count = 3;\\nConsole.WriteLine($\"{name} {count}\");\\n' > Program.cs",
                        line: 3, local: "count", value: "3"),
        "dart": Probe(folder: "/tmp/ais-kit/dart/bin", file: "main.dart",
                      files: ["main.dart": "void main() {\n  final count = 3;\n  print('count $count');\n}\n"],
                      setup: "cd .. && printf 'name: probe\\nenvironment:\\n  sdk: ^3.0.0\\n' > pubspec.yaml && dart pub get >/dev/null",
                      line: 3, local: "count", value: "3"),
        "flutter": Probe(folder: "/tmp/ais-kit/flutter/test", file: "count_test.dart",
                         files: ["count_test.dart": "import 'package:flutter_test/flutter_test.dart';\n\nvoid main() {\n  test('counts', () {\n    final count = 3;\n    expect(count, 3);\n  });\n}\n"],
                         setup: "cd .. && flutter create --empty --project-name probe . >/dev/null 2>&1 && flutter pub get >/dev/null",
                         line: 6, local: "count", value: "3"),
        "c": Probe(folder: "/tmp/ais-kit/c", file: "main.cpp",
                   files: ["main.cpp": "#include <cstdio>\n\nint main() {\n    int count = 3;\n    std::printf(\"%d\\n\", count);\n    return 0;\n}\n"],
                   setup: nil, line: 5, local: "count", value: "3"),
        "java": Probe(folder: "/tmp/ais-kit/java", file: "Hello.java",
                      files: ["Hello.java": "public class Hello {\n    public static void main(String[] args) {\n        int count = 3;\n        System.out.println(count);\n    }\n}\n"],
                      setup: nil, line: 4, local: "count", value: "3"),
        "maven": Probe(folder: "/tmp/ais-kit/maven/src/main/java/demo", file: "Main.java",
                       files: ["Main.java": "package demo;\n\npublic class Main {\n    public static void main(String[] args) {\n        int count = 3;\n        System.out.println(count);\n    }\n}\n"],
                       setup: "printf '<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><modelVersion>4.0.0</modelVersion><groupId>demo</groupId><artifactId>app</artifactId><version>1.0</version><properties><maven.compiler.release>21</maven.compiler.release></properties></project>\\n' > /tmp/ais-kit/maven/pom.xml",
                       line: 6, local: "count", value: "3"),
        "junit": Probe(folder: "/tmp/ais-kit/junit/src/test/java/demo", file: "MathTest.java",
                       files: ["MathTest.java": "package demo;\n\nimport static org.junit.jupiter.api.Assertions.assertEquals;\n\nimport org.junit.jupiter.api.Test;\n\nclass MathTest {\n    @Test\n    void adds() {\n        int count = 3;\n        assertEquals(3, count);\n    }\n}\n"],
                       setup: "printf '<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><modelVersion>4.0.0</modelVersion><groupId>demo</groupId><artifactId>app</artifactId><version>1.0</version><properties><maven.compiler.release>21</maven.compiler.release></properties><dependencies><dependency><groupId>org.junit.jupiter</groupId><artifactId>junit-jupiter</artifactId><version>5.11.4</version><scope>test</scope></dependency></dependencies><build><plugins><plugin><artifactId>maven-surefire-plugin</artifactId><version>3.5.2</version></plugin></plugins></build></project>\\n' > /tmp/ais-kit/junit/pom.xml",
                       line: 11, local: "count", value: "3"),
        // Gradle isn't in the Java kit: this one wants `gradle` on the sandbox's PATH.
        "gradle": Probe(folder: "/tmp/ais-kit/gradle/src/test/java/demo", file: "MathTest.java",
                        files: ["MathTest.java": "package demo;\n\nimport static org.junit.jupiter.api.Assertions.assertEquals;\n\nimport org.junit.jupiter.api.Test;\n\nclass MathTest {\n    @Test\n    void adds() {\n        int count = 3;\n        assertEquals(3, count);\n    }\n}\n"],
                        setup: "printf 'plugins { java }\\nrepositories { mavenCentral() }\\ndependencies {\\n    testImplementation(\"org.junit.jupiter:junit-jupiter:5.11.4\")\\n    testRuntimeOnly(\"org.junit.platform:junit-platform-launcher\")\\n}\\ntasks.test { useJUnitPlatform() }\\n' > /tmp/ais-kit/gradle/build.gradle.kts && printf 'rootProject.name = \"probe\"\\n' > /tmp/ais-kit/gradle/settings.gradle.kts",
                        line: 11, local: "count", value: "3"),
        // Kotlin in a Gradle project, with the kotlin kit.
        "kotlin": Probe(folder: "/tmp/ais-kit/kotlin/src/main/kotlin/demo", file: "main.kt",
                        files: ["main.kt": "package demo\n\nfun main() {\n    val count = 3\n    println(count)\n}\n"],
                        setup: "printf 'plugins {\\n    kotlin(\"jvm\") version \"2.3.0\"\\n    application\\n}\\nrepositories { mavenCentral() }\\ndependencies { testImplementation(kotlin(\"test\")) }\\napplication { mainClass = \"demo.MainKt\" }\\ntasks.test { useJUnitPlatform() }\\n' > /tmp/ais-kit/kotlin/build.gradle.kts && printf 'rootProject.name = \"probe\"\\n' > /tmp/ais-kit/kotlin/settings.gradle.kts",
                        line: 5, local: "count", value: "3"),
        "kotlin-test": Probe(folder: "/tmp/ais-kit/kotlin-test/src/test/kotlin/demo", file: "MathTest.kt",
                             files: ["MathTest.kt": "package demo\n\nimport kotlin.test.Test\nimport kotlin.test.assertEquals\n\nclass MathTest {\n    @Test\n    fun adds() {\n        val count = 3\n        assertEquals(3, count)\n    }\n}\n"],
                             setup: "printf 'plugins {\\n    kotlin(\"jvm\") version \"2.3.0\"\\n    application\\n}\\nrepositories { mavenCentral() }\\ndependencies { testImplementation(kotlin(\"test\")) }\\napplication { mainClass = \"demo.MainKt\" }\\ntasks.test { useJUnitPlatform() }\\n' > /tmp/ais-kit/kotlin-test/build.gradle.kts && printf 'rootProject.name = \"probe\"\\n' > /tmp/ais-kit/kotlin-test/settings.gradle.kts",
                             line: 10, local: "count", value: "3"),
        // A package's executable, with the swift kit; the value in a function, as main.swift's own are globals.
        // In the VM of a Mac with SME (M4 and later), whose LLDB server crashes, it runs under the native kit's
        // gdbserver for Swift's LLDB: STUDIO_KIT_LANGUAGES=swift wants a sandbox with both kits.
        "swift": Probe(folder: "/tmp/ais-kit/swift/Sources/Probe", file: "main.swift",
                       files: ["main.swift": "func run() {\n    let count = 3\n    print(count)\n}\nrun()\n"],
                       setup: "printf '// swift-tools-version: 6.0\\nimport PackageDescription\\nlet package = Package(name: \"Probe\", targets: [.executableTarget(name: \"Probe\")])\\n' > /tmp/ais-kit/swift/Package.swift",
                       line: 3, local: "count", value: "3"),
        "rust": Probe(folder: "/tmp/ais-kit/rust/src", file: "main.rs",
                      files: [:], setup: "cd .. && cargo init --quiet --name probe . && printf 'fn main() {\\n    let count = 3;\\n    println!(\"{count}\");\\n}\\n' > src/main.rs",
                      line: 3, local: "count", value: "3"),
    ]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KIT_SANDBOX"] != nil), .timeLimit(.minutes(20)))
    func eachLanguageDebugsInTheSandbox() async throws {
        let environment = ProcessInfo.processInfo.environment
        let host = SandboxHost(name: environment["STUDIO_KIT_SANDBOX"]!)
        let languages = (environment["STUDIO_KIT_LANGUAGES"] ?? "go").split(separator: ",").map(String.init)
        for language in languages {
            let probe = try #require(Self.probes[language], "no probe for \(language)")
            _ = try await host.run("rm -rf /tmp/ais-kit/\(language) && mkdir -p \(probe.folder)", in: "/tmp", timeout: .seconds(30))
            for (name, text) in probe.files { try await host.write(Data(text.utf8), to: probe.folder + "/" + name) }
            if let setup = probe.setup {
                let done = try await host.run(setup, in: probe.folder, timeout: .seconds(600))
                #expect(done.status == 0, "\(language) setup: \(done.output.suffix(1000))")
            }
            let text = String(decoding: try await host.read(probe.folder + "/" + probe.file), as: UTF8.self)
            // A program's main, else the file's first test.
            let entries = EntryPoints.find(fileName: probe.file, text: text)
            let entry = try #require(entries.first { $0.kind == .main } ?? entries.first { $0.kind == .test }, "\(language): no entry")
            let configuration = try #require(DebugConfiguration.entry(entry, folder: probe.folder, file: probe.file))
            let session = try await DebugSession.start(configuration, on: host, onMac: false, breakpoints: [probe.folder + "/" + probe.file: [probe.line]])
            var thread: Int?
            var output = ""
            for await event in session.events {
                if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
                if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { thread = event.body["threadId"]?.intValue; break }
                if event.name == "terminated" { break }
            }
            guard let stopped = thread else {
                Issue.record("\(language) never stopped: \(output.suffix(2000))")
                await session.stop()
                continue
            }
            let top = try #require(try await session.stackTrace(thread: stopped).first)
            var values: [String: String] = [:]
            for scope in try await session.scopes(frame: top.id) where !scope.expensive {
                for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
            }
            #expect(top.line == probe.line && values[probe.local] == probe.value, "\(language): line \(top.line), \(values)")
            await session.stop()
        }
    }
}

extension LiveEditorDebugTests {
    /// Conditions, logpoints, changing a value and stopping on a raised exception, under debugpy.
    @Test(.timeLimit(.minutes(5)))
    func conditionsLogpointsValuesAndExceptions() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = """
        def run():
            total = 0
            for i in range(5):
                doubled = i * 2
                total += doubled
            print('total', total)
            try:
                raise ValueError('caught on purpose')
            except ValueError:
                pass

        if __name__ == '__main__':
            run()

        """
        let file = folder + "/loop.py"
        try text.write(toFile: file, atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "loop.py", text: text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "loop.py"))
        let breakpoints = [file: [
            SourceBreakpoint(line: 5, condition: "i == 3"),
            SourceBreakpoint(line: 4, logMessage: "step {i}"),
        ]]
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, sourceBreakpoints: breakpoints, exceptions: ["raised"])
        #expect(await session.exceptionFilters.map(\.filter).contains("raised"))
        let (conditions, logPoints, setVariable) = (await session.supportsConditions, await session.supportsLogPoints, await session.supportsSetVariable)
        #expect(conditions && logPoints && setVariable)

        // `print('total', total)` arrives in pieces and a logpoint's line (one whole event) can land between them,
        // so the logpoints' lines are kept apart from the program's own output.
        var output = ""
        var stdout = ""
        func take(_ event: DAPEvent) {
            guard event.name == "output" else { return }
            let text = event.body["output"]?.stringValue ?? ""
            if text.hasPrefix("step ") { output += text } else { stdout += text }
        }
        /// The program printed its whole `total` line.
        var printedTotal: Bool { stdout.range(of: "total").map { stdout[$0.upperBound...].contains("\n") } ?? false }
        func nextStop() async -> (thread: Int, reason: String)? {
            for await event in session.events {
                take(event)
                if event.name == "stopped" { return (event.body["threadId"]?.intValue ?? 1, event.body["reason"]?.stringValue ?? "") }
                if event.name == "terminated" { return nil }
            }
            return nil
        }
        let first = try #require(await nextStop())
        let top = try #require(try await session.stackTrace(thread: first.thread).first)
        #expect(top.line == 5)
        let locals = try #require(try await session.scopes(frame: top.id).first)
        let values = try await session.variables(locals.reference)
        #expect(values.first { $0.name == "i" }?.value == "3", "\(values)")
        // Changed while stopped: the program goes on with it.
        #expect(try await session.setVariable("doubled", to: "100", in: locals.reference) == "100")
        #expect(try await session.evaluate("doubled", frame: top.id, context: "watch") == "100")
        try await session.step(.continue, thread: first.thread)

        let raised = try #require(await nextStop())
        #expect(raised.reason == "exception", "\(raised)")
        try await session.step(.continue, thread: raised.thread)
        // The program's last output can come after `terminated`: read on until it does, three seconds at most.
        var ended = false
        for await event in session.events {
            take(event)
            if event.name == "terminated", !ended {
                ended = true
                Task { try? await Task.sleep(for: .seconds(3)); await session.stop() }
            }
            if ended && printedTotal { break }
        }
        await session.stop()
        // 0+2+4+100+8: the changed value counted; the logpoint printed each step without stopping.
        #expect(stdout.contains("total 114"), "\(stdout)")
        #expect(output.contains("step 0") && output.contains("step 4"), "\(output)")
    }
}

extension LiveEditorDebugTests {
    struct LoopProbe {
        let file: String
        let text: String
        let setup: String?
        /// The line inside the loop, where `i` is in scope.
        let line: Int
        let condition: String
        let log: String
    }

    static let loops: [String: LoopProbe] = [
        "go": LoopProbe(file: "main.go", text: "package main\n\nimport \"fmt\"\n\nfunc main() {\n\ttotal := 0\n\tfor i := 0; i < 5; i++ {\n\t\ttotal += i\n\t}\n\tfmt.Println(\"total\", total)\n}\n",
                        setup: "printf 'module probe\\n\\ngo 1.22\\n' > go.mod", line: 8, condition: "i == 3", log: "step {i}"),
        "node": LoopProbe(file: "loop.js", text: "let total = 0;\nfor (let i = 0; i < 5; i++) {\n  total += i;\n}\nconsole.log('total', total);\n",
                          setup: nil, line: 3, condition: "i === 3", log: "step {i}"),
        "cpp": LoopProbe(file: "main.cpp", text: "#include <cstdio>\n\nint main() {\n    int total = 0;\n    for (int i = 0; i < 5; i++) {\n        total += i;\n    }\n    std::printf(\"total %d\\n\", total);\n    return 0;\n}\n",
                         setup: nil, line: 6, condition: "i == 3", log: "step {i}"),
        "rust": LoopProbe(file: "main.rs", text: "fn main() {\n    let mut total = 0;\n    for i in 0..5 {\n        total += i;\n    }\n    println!(\"total {total}\");\n}\n",
                          setup: "mv main.rs /tmp/ais-probe-main.rs && cargo init --quiet --name probe . && mv /tmp/ais-probe-main.rs src/main.rs", line: 4, condition: "i == 3", log: "step {i}"),
        "dart": LoopProbe(file: "main.dart", text: "void main() {\n  var total = 0;\n  for (var i = 0; i < 5; i++) {\n    total += i;\n  }\n  print('total $total');\n}\n",
                          setup: nil, line: 4, condition: "i == 3", log: "step {i}"),
    ]

    /// A condition stops at the third pass and a logpoint prints every pass without stopping, for each
    /// debugger on this Mac.
    @Test(.timeLimit(.minutes(10)), arguments: ["go", "node", "cpp", "rust", "dart"])
    func conditionsAndLogpointsEverywhere(_ language: String) async throws {
        let probe = try #require(Self.loops[language])
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try probe.text.write(toFile: folder + "/" + probe.file, atomically: true, encoding: .utf8)
        if let setup = probe.setup { try await Self.shell(setup, in: folder) }
        let place = language == "rust" ? folder + "/src" : folder
        let entry = try #require(EntryPoints.find(fileName: probe.file, text: probe.text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: place, file: probe.file))
        let file = place + "/" + probe.file
        // The logpoint one line above the condition's when it can be, on the same line otherwise.
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, sourceBreakpoints: [file: [
            SourceBreakpoint(line: probe.line, condition: probe.condition),
        ]])
        var output = ""
        var stopped: Int?
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { stopped = event.body["threadId"]?.intValue ?? 1; break }
            if event.name == "terminated" { break }
        }
        let thread = try #require(stopped, "\(language) never stopped: \(output.suffix(1500))")
        let top = try #require(try await session.stackTrace(thread: thread).first)
        var values: [String: String] = [:]
        for scope in try await session.scopes(frame: top.id) where !scope.expensive {
            for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
        }
        #expect(values["i"] == "3", "\(language): \(values)")
        // Now the condition goes and a logpoint takes its place: the rest runs without stopping, logging.
        try await session.setBreakpoints(file, [SourceBreakpoint(line: probe.line, logMessage: probe.log)])
        try await session.step(.continue, thread: thread)
        var stoppedAgain = false
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            // Dart pauses an isolate as it exits, which the app resumes.
            if event.name == "stopped", event.body["reason"]?.stringValue == "exit" {
                try await session.step(.continue, thread: event.body["threadId"]?.intValue ?? 1)
                continue
            }
            if event.name == "stopped" { stoppedAgain = true; output += "[stopped: \(event.body)]"; break }
            if event.name == "terminated" || event.name == "exited" { break }
        }
        await session.stop()
        let logs = await session.supportsLogPoints
        #expect(!stoppedAgain, "\(language) stopped at the logpoint (adapter says logpoints: \(logs)): \(output.suffix(600))")
        #expect(output.contains("step 4"), "\(language): \(output.suffix(800))")
    }
}

extension LiveEditorDebugTests {
    /// A Swift Testing function and an XCTest method of a package, each debugged by itself.
    @Test(.timeLimit(.minutes(8)))
    func swiftTestsOfBothKinds() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try await Self.shell("swift package init --type library --name Calc >/dev/null", in: folder)
        let text = """
        import Testing
        import XCTest
        @testable import Calc

        @Test func adds() {
            let total = 2 + 3
            print("total", total)
            #expect(total == 5)
        }

        final class LegacyTests: XCTestCase {
            func testMultiplies() {
                let product = 2 * 3
                XCTAssertEqual(product, 6)
            }
        }

        """
        let tests = folder + "/Tests/CalcTests"
        try text.write(toFile: tests + "/CalcTests.swift", atomically: true, encoding: .utf8)
        let entries = EntryPoints.find(fileName: "CalcTests.swift", text: text)
        for (name, line, local, value) in [("adds", 7, "total", "5"), ("LegacyTests/testMultiplies", 14, "product", "6")] {
            let entry = try #require(entries.first { $0.name == name })
            let configuration = try #require(DebugConfiguration.entry(entry, folder: tests, file: "CalcTests.swift"))
            // The nested XCTest runner must not try to join the parent xcodebuild session.
            var arguments = try #require(configuration.arguments.objectValue)
            if name.contains("/") {
                arguments["initCommands"] = .array([.string("settings set target.inherit-env false")])
            }
            let (values, output) = try await Self.locals(configuration.with(arguments: .object(arguments)), file: tests + "/CalcTests.swift", line: line)
            #expect(values[local] == value, "\(name): \(values) \(output.suffix(600))")
        }
    }
}

extension LiveEditorDebugTests {
    /// A lone Java file under java-debug in Eclipse's language server, which is fetched the first time (about
    /// 50 MB): stopped at the breakpoint with its locals. `STUDIO_JAVA_LIVE=1` runs it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_JAVA_LIVE"] != nil), .timeLimit(.minutes(10)))
    func javaMainStops() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text = "public class Hello {\n    static String greet(String name) {\n        String message = \"hello \" + name;\n        return message;\n    }\n\n    public static void main(String[] args) {\n        int count = 3;\n        System.out.println(greet(\"ann\") + count);\n    }\n}\n"
        try text.write(toFile: folder + "/Hello.java", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "Hello.java", text: text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "Hello.java"))
        let (values, output) = try await Self.locals(configuration, file: folder + "/Hello.java", line: 4)
        #expect(values["message"] == "\"hello ann\"", "\(values) \(output.suffix(1500))")
    }

    /// Kotlin in a Gradle project under the debugger of JetBrains' Kotlin language server, which is fetched the
    /// first time (about 370 MB) and imports the project: stopped in main with its locals. `STUDIO_KOTLIN_LIVE=1`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KOTLIN_LIVE"] != nil), .timeLimit(.minutes(30)))
    func kotlinMainStops() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "rootProject.name = \"probe\"\n".write(toFile: root + "/settings.gradle.kts", atomically: true, encoding: .utf8)
        try "plugins {\n    kotlin(\"jvm\") version \"2.3.0\"\n    application\n}\nrepositories { mavenCentral() }\napplication { mainClass = \"demo.MainKt\" }\n"
            .write(toFile: root + "/build.gradle.kts", atomically: true, encoding: .utf8)
        let folder = root + "/src/main/kotlin/demo"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let text = "package demo\n\nfun main() {\n    val count = 3\n    println(count)\n}\n"
        try text.write(toFile: folder + "/main.kt", atomically: true, encoding: .utf8)
        let entry = try #require(EntryPoints.find(fileName: "main.kt", text: text).first)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: folder, file: "main.kt"))
        let (values, output) = try await Self.locals(configuration, file: folder + "/main.kt", line: 5)
        #expect(values["count"] == "3", "\(values) \(output.suffix(1500))")
    }

    /// A test under Node's own runner and one under Vitest: each runs by its name, and stops inside when debugged.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")), .timeLimit(.minutes(8)), arguments: ["node", "vitest"])
    func javaScriptTests(_ runner: String) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let text: String
        if runner == "vitest" {
            try "{\"name\": \"probe\", \"type\": \"module\", \"devDependencies\": {\"vitest\": \"*\"}}\n".write(toFile: folder + "/package.json", atomically: true, encoding: .utf8)
            try await Self.shell("npm install --silent --no-audit --no-fund >/dev/null 2>&1", in: folder)
            text = "import { test, expect } from 'vitest';\n\ntest('adds', () => {\n  const total = 2 + 3;\n  expect(total).toBe(5);\n});\n\ntest('other', () => {\n  expect(1).toBe(1);\n});\n"
        } else {
            text = "import { test } from 'node:test';\nimport assert from 'node:assert';\n\ntest('adds', () => {\n  const total = 2 + 3;\n  assert.equal(total, 5);\n});\n\ntest('other', () => {\n  assert.equal(1, 1);\n});\n"
        }
        let file = "sum.test.mjs"
        try text.write(toFile: folder + "/" + file, atomically: true, encoding: .utf8)
        let entries = EntryPoints.find(fileName: file, text: text)
        #expect(entries.map(\.name) == ["main", "adds", "other"])
        let test = try #require(entries.first { $0.name == "adds" })
        let run = try #require(test.runConfiguration(folder: folder, file: file))
        let ran = try await LocalHost().run("export PATH=/opt/homebrew/bin:$PATH; " + run.command, in: folder, timeout: .seconds(300))
        #expect(ran.status == 0, "\(runner): \(ran.output.suffix(800))")
        // Vitest under js-debug waits for its worker forever (not yet resolved): only Node's runner is debugged.
        let line = 6
        let (values, output) = try await Self.locals(try #require(DebugConfiguration.entry(test, folder: folder, file: file)), file: folder + "/" + file, line: line)
        #expect(values["total"] == "5", "\(runner): \(values) \(output.suffix(800))")
    }
}

@Suite struct JavaDebugConfigurationTests {
    @Test func aMainGoesToJavasDebuggerThroughItsLanguageServer() throws {
        let entry = EntryPoint(line: 6, kind: .main, name: "demo.app.Main", language: .java)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: "/w/src/main/java/demo/app", file: "Main.java"))
        #expect(configuration.type == "java")
        #expect(configuration.arguments["mainClass"] == .string("demo.app.Main"))
        #expect(configuration.arguments["file"] == .string("/w/src/main/java/demo/app/Main.java"))
        #expect(try DebugAdapters.start(for: configuration, onMac: true) == .java)
    }

    @Test func kotlinGoesToTheKotlinServersDebugger() throws {
        let main = try #require(DebugConfiguration.entry(EntryPoint(line: 3, kind: .main, name: "demo.MainKt", language: .kotlin), folder: "/w/src/main/kotlin/demo", file: "main.kt"))
        #expect(main.type == "kotlin" && main.request == "launch")
        #expect(main.arguments["mainClass"] == .string("demo.MainKt"))
        #expect(main.arguments["file"] == .string("/w/src/main/kotlin/demo/main.kt"))
        #expect(try DebugAdapters.start(for: main, onMac: true) == .kotlin)
        let test = try #require(DebugConfiguration.entry(EntryPoint(line: 5, kind: .test, name: "MathTest#adds", language: .kotlin), folder: "/w/src/test/kotlin", file: "MathTest.kt"))
        #expect(test.type == "kotlin" && test.request == "attach" && test.background?.contains("suspend=y") == true)
        // VS Code's Kotlin configurations.
        for type in ["intellij_jvm", "intellij_gradle"] {
            #expect(try DebugAdapters.start(for: DebugConfiguration(name: "k", type: type, request: "launch", arguments: .object([:]), workspace: "/w"), onMac: true) == .kotlin)
        }
    }

    @Test func aJUnitTestIsJoinedWhereItsJVMWaits() throws {
        let entry = EntryPoint(line: 9, kind: .test, name: "MathTest#adds", language: .java)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: "/w/src/test/java/demo", file: "MathTest.java"))
        #expect(configuration.type == "java")
        #expect(configuration.request == "attach")
        #expect(try DebugAdapters.start(for: configuration, onMac: true) == .java)
        let background = try #require(configuration.background)
        #expect(background.contains("mvn test -Dtest="), "\(background)")
        #expect(background.contains("MathTest#adds") && background.contains("--tests") && background.contains("MathTest.adds"))
        #expect(background.contains("suspend=y"))
        // The port the runner says becomes a number.
        let joined = configuration.filled(fromPrepared: "[INFO] T E S T S\n@ai-studio:port=41234\n@ai-studio:ready\n")
        #expect(joined.arguments["port"] == .number(41234))
        #expect(joined.arguments["hostName"] == .string("localhost"))
        #expect(joined.background == background)
    }
}

/// Debugging on this Mac what a project elsewhere holds: its working copy brought to a copy here, built and
/// launched there, the breakpoint and the stack by the project's own paths.
@Suite struct MacCopyDebugTests {
    @Test func aConfigurationMovesToTheCopyAndBack() {
        let flutter = DebugConfiguration(name: "app", type: "dart", request: "launch",
                                         arguments: .object(["program": .string("/w/app/lib/main.dart"), "cwd": .string("/w/app"),
                                                             "deviceId": .string(FlutterMacDevice.named("emulator-5554")),
                                                             "args": .array([.string("--root=/w/app"), .string("/w/application")])]),
                                         workspace: "/w/app", prepare: "cd '/w/app' && flutter pub get")
        let moved = flutter.onMacCopy("/m/app/.git/ai-studio-worktrees/build-1", of: "/w/app")
        #expect(moved.onMac && moved.workspace == "/m/app/.git/ai-studio-worktrees/build-1")
        #expect(moved.arguments["program"]?.stringValue == "/m/app/.git/ai-studio-worktrees/build-1/lib/main.dart")
        #expect(moved.arguments["deviceId"]?.stringValue == "emulator-5554")
        #expect(moved.arguments["args"] == .array([.string("--root=/m/app/.git/ai-studio-worktrees/build-1"), .string("/w/application")]), "a longer name isn't the folder")
        #expect(moved.prepare == "cd '/m/app/.git/ai-studio-worktrees/build-1' && flutter pub get")
        let map = SourceMap(moved)
        #expect(map.remote("/w/app/lib/main.dart") == "/m/app/.git/ai-studio-worktrees/build-1/lib/main.dart")
        #expect(map.local("/m/app/.git/ai-studio-worktrees/build-1/lib/main.dart") == "/w/app/lib/main.dart")
        #expect(map.local("/opt/flutter/packages/flutter/lib/x.dart") == "/opt/flutter/packages/flutter/lib/x.dart")
        // Kept through later changes, such as the device or the verbose flag.
        #expect(moved.verbose().copied?.copy == moved.copied?.copy)
    }

    @Test func anXcodeAppIsBuiltThenLaunchedOrAttachedOnASimulator() {
        let mac = DebugConfiguration.xcodeApp(folder: "/w/app", scheme: "App", simulator: nil)
        #expect(mac.onMac && mac.request == "launch" && mac.name == "Xcode: App (Mac)")
        #expect(mac.arguments["program"]?.stringValue == "${prepared:program}")
        let simulator = DebugConfiguration.xcodeApp(folder: "/w/app", scheme: nil, simulator: "booted")
        #expect(simulator.request == "attach" && simulator.arguments["pid"]?.stringValue == "${prepared:pid}")
        #expect(simulator.prepare?.contains("simctl launch --wait-for-debugger") == true)
    }
}

extension LiveEditorDebugTests {
    /// The project "elsewhere" is a clone here, as sbx makes one; its working copy goes to a copy in the "Mac's"
    /// repository, xcodebuild builds the package's executable there, LLDB stops at the line set in the project.
    @Test(.timeLimit(.minutes(10)))
    func anXcodeBuiltProgramFromACopyStopsAtTheProjectsLine() async throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let mac = root + "/mac", project = root + "/project"
        try FileManager.default.createDirectory(atPath: mac, withIntermediateDirectories: true)
        try await Self.shell("swift package init --type executable --name Probe >/dev/null && printf '.build/\\n' >> .gitignore && git init -q -b main && git add -A && git -c user.email=t@t -c user.name=t commit -qm init", in: mac)
        try await Self.shell("git clone -q \(mac) \(project)", in: root)
        // Changed "in the sandbox", not committed.
        let text = "@main\nstruct Probe {\n    static func main() {\n        let name = \"sandbox\"\n        let count = 7\n        print(name, count)\n    }\n}\n"
        let sources = project + "/Sources/Probe"
        for old in ["Probe.swift", "main.swift"] { try? FileManager.default.removeItem(atPath: sources + "/" + old) }
        try text.write(toFile: sources + "/App.swift", atomically: true, encoding: .utf8)

        let copy = try await MacBuildCopy.sync(project, on: LocalHost(), into: mac, task: "debug")
        let configuration = DebugConfiguration.xcodeApp(folder: project, scheme: "Probe", simulator: nil).onMacCopy(copy, of: project)
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [sources + "/App.swift": [6]])
        var thread: Int?
        var output = ""
        for await event in session.events {
            if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { thread = event.body["threadId"]?.intValue; break }
            if event.name == "terminated" { break }
        }
        let stopped = try #require(thread, "never stopped: \(output.suffix(3000))")
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == 6 && top.path == sources + "/App.swift", "stopped at \(top.line) in \(top.path ?? "?")")
        var values: [String: String] = [:]
        for scope in try await session.scopes(frame: top.id).prefix(2) {
            for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
        }
        #expect(values["count"] == "7" && values["name"]?.contains("sandbox") == true, "\(values)")
        await session.stop()
    }
}

@Suite struct MacCopyRunTests {
    @Test func aFlutterRunOnADeviceOfTheMacsMovesToTheCopy() {
        let run = RunConfiguration(name: "app", source: .flutter, steps: [
            .init(command: "flutter run -d \"$STUDIO_FLUTTER_DEVICE\" '/w/app/lib/main.dart'", folder: "/w/app",
                  environment: [FlutterDevices.deviceVariable: FlutterMacDevice.named("iPhone-17")]),
        ])
        #expect(run.goesToMacDevice)
        let moved = run.onMacCopy("/m/copy", of: "/w/app")
        #expect(moved.folder == "/m/copy")
        #expect(moved.command == "flutter run -d \"$STUDIO_FLUTTER_DEVICE\" '/m/copy/lib/main.dart'")
        #expect(moved.steps[0].environment[FlutterDevices.deviceVariable] == "iPhone-17")
        #expect(!moved.goesToMacDevice)
        #expect(!RunConfiguration(name: "web", source: .flutter, steps: [.init(command: "flutter run", folder: "/w/app", environment: [FlutterDevices.deviceVariable: "chrome"])]).goesToMacDevice)
    }
}

extension FlutterAppDebugTests {
    /// A Flutter app of a project "elsewhere" (a clone here, as sbx makes one) on this Mac's desktop: its working
    /// copy, changed and not committed, brought to a copy here, debugged there, stopped at the line set in the
    /// project and shown by the project's path. With `STUDIO_FLUTTER_APP=1`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_FLUTTER_APP"] != nil), .timeLimit(.minutes(8)))
    func aFlutterAppOfAProjectElsewhereStopsOnTheMacFromItsCopy() async throws {
        let simulator = ProcessInfo.processInfo.environment["STUDIO_FLUTTER_SIMULATOR"]
        if let simulator { try #require(UUID(uuidString: simulator) != nil) }
        let emulator = ProcessInfo.processInfo.environment["STUDIO_FLUTTER_EMULATOR"]
        if let emulator { try #require(emulator.wholeMatch(of: /emulator-[0-9]+/) != nil && simulator == nil) }
        let platform = emulator != nil ? "android" : simulator == nil ? "macos" : "ios"
        let device = emulator ?? simulator ?? "macos"
        // Under the home folder, as projects are: no /var and /private/var for the tools to tell apart.
        let parent = NSHomeDirectory() + "/Library/Caches/ai-studio-tests/flutter-copy-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let made = try await LocalHost().run("flutter create --offline --platforms=\(platform) --empty --project-name probe mac && cd mac && git init -q -b main && git add -A && git -c user.email=t@t -c user.name=t commit -qm init && cd .. && git clone -q mac project",
                                             in: parent, timeout: .seconds(300))
        #expect(made.status == 0, "\(made.output.suffix(800))")
        let mac = parent + "/mac", project = parent + "/project"
        // The breakpoint in a timer's callback, which runs again and again: none of a race with the breakpoints' setting.
        let text = "import 'dart:async';\nimport 'package:flutter/material.dart';\n\nvoid main() { final initial = 'sandbox';\n  Timer.periodic(const Duration(seconds: 1), (_) {\n    final where = currentMarker();\n    debugPrint('$initial:$where');\n  });\n  runApp(const MaterialApp(home: Text('x')));\n}\nString currentMarker() => 'sandbox';\n"
        try text.write(toFile: project + "/lib/main.dart", atomically: true, encoding: .utf8)

        if emulator != nil {
            let wrapper = mac + "/android/gradlew"
            let script = try String(contentsOfFile: wrapper, encoding: .utf8)
            let offline = script.replacingOccurrences(of: "org.gradle.wrapper.GradleWrapperMain", with: "org.gradle.wrapper.GradleWrapperMain --offline")
            try #require(offline != script)
            try offline.write(toFile: wrapper, atomically: false, encoding: .utf8)
        }
        let copy = try await MacBuildCopy.sync(project, on: LocalHost(), into: mac, task: "flutter")
        let entry = EntryPoint(line: 4, kind: .main, name: "main", language: .dart)
        let configuration = try #require(DebugConfiguration.entry(entry, folder: project + "/lib", file: "main.dart"))
            .on(flutterDevice: FlutterMacDevice.named(device)).onMacCopy(copy, of: project)
        #expect(configuration.arguments["deviceId"]?.stringValue == device)
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [project + "/lib/main.dart": [7]])
        var launchedDevice: String?
        var thread: Int?
        var console = ""
        for await event in session.events {
            if event.name == "flutter.appStart" { launchedDevice = event.body["deviceId"]?.stringValue }
            if event.name == "output" { console += event.body["output"]?.stringValue ?? "" }
            if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { thread = event.body["threadId"]?.intValue; break }
            if event.name == "terminated" { break }
        }
        if platform != "macos" { #expect(launchedDevice == device) }
        let stopped = try #require(thread, "never stopped: \(console.suffix(3000))")
        let top = try #require(try await session.stackTrace(thread: stopped).first)
        #expect(top.line == 7 && top.path == project + "/lib/main.dart", "stopped at \(top.line) in \(top.path ?? "?")")
        do {
            _ = try await session.setBreakpoints(project + "/lib/main.dart", lines: [])
            try await session.step(.continue, thread: stopped)
            // Reload keeps main's captured state. Restart must run main again.
            for (command, marker, expected) in [("hotReload", "updated", "sandbox:updated"),
                                                ("hotRestart", "restarted", "restarted:restarted")] {
                let edit = text.replacingOccurrences(of: "sandbox", with: marker)
                try edit.write(toFile: project + "/lib/main.dart", atomically: true, encoding: .utf8)
                _ = try await MacBuildCopy.sync(project, on: LocalHost(), into: mac, task: "flutter")
                try await session.custom(command)
                var output = ""
                for await event in session.events {
                    if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
                    if output.contains(expected) || event.name == "terminated" || output.components(separatedBy: "\n").count > 30 { break }
                }
                try #require(output.contains(expected), "\(command): \(output.suffix(1200))")
            }
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
    }
}

/// Both on one device and one app: one after the other.
@Suite(.serialized) struct AndroidDebugLiveTests {
/// A native Android app (`STUDIO_ANDROID_PROJECT=<folder>` whose MainActivity.java logs at `STUDIO_ANDROID_LINE`) on
/// a running emulator (`STUDIO_ANDROID_DEVICE`): built, installed, started waiting for the debugger, joined over
/// JDWP, stopped at the line with its locals.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ANDROID_PROJECT"] != nil && ProcessInfo.processInfo.environment["STUDIO_ANDROID_DEVICE"] != nil),
      .timeLimit(.minutes(30)))
    func anAndroidAppStopsAtItsLine() async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = environment["STUDIO_ANDROID_PROJECT"]!
    let line = Int(environment["STUDIO_ANDROID_LINE"] ?? "") ?? 13
    let file = try #require(FileManager.default.enumerator(atPath: folder)?.compactMap { $0 as? String }.first { $0.hasSuffix("MainActivity.java") && !$0.contains("/build/") })
    let configuration = DebugConfiguration.androidApp(folder: folder, device: environment["STUDIO_ANDROID_DEVICE"])
    let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [folder + "/" + file: [line]])
    var thread: Int?
    var output = ""
    for await event in session.events {
        if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
        if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { thread = event.body["threadId"]?.intValue; break }
        if event.name == "terminated" { break }
    }
    let stopped = try #require(thread, "never stopped: \(output.suffix(3000))")
    let top = try #require(try await session.stackTrace(thread: stopped).first)
    #expect(top.line == line && top.path?.hasSuffix("MainActivity.java") == true, "stopped at \(top.line) in \(top.path ?? "?")")
    var values: [String: String] = [:]
    for scope in try await session.scopes(frame: top.id).prefix(2) {
        for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
    }
    // d8 keeps the int; a constant string it may leave out of the locals.
    #expect(values["count"] == "7", "\(values)")
    await session.stop()
}

/// The same app as a project elsewhere: a clone of it (as sbx makes one) changed and not committed, brought to a copy
/// in the Android project's repository here, debugged from the copy, the stop shown by the clone's own path.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ANDROID_PROJECT"] != nil && ProcessInfo.processInfo.environment["STUDIO_ANDROID_DEVICE"] != nil),
      .timeLimit(.minutes(30)))
    func anAndroidAppOfAProjectElsewhereStopsAtTheProjectsLine() async throws {
    let environment = ProcessInfo.processInfo.environment
    let mac = environment["STUDIO_ANDROID_PROJECT"]!
    let project = (mac as NSString).deletingLastPathComponent + "/elsewhere-\(UUID().uuidString.prefix(6))"
    defer { try? FileManager.default.removeItem(atPath: project) }
    let cloned = try await LocalHost().run("git clone -q \(mac) \(project)", in: "/", timeout: .seconds(120))
    #expect(cloned.status == 0, "\(cloned.output)")
    let file = project + "/app/src/main/java/tech/aida/probe/MainActivity.java"
    let text = try String(contentsOfFile: file, encoding: .utf8).replacingOccurrences(of: "int count = 7;", with: "int count = 11;")
    try text.write(toFile: file, atomically: true, encoding: .utf8)
    let copy = try await MacBuildCopy.sync(project, on: LocalHost(), into: mac, task: "android")
    defer { Task { await MacBuildCopy.remove(task: "android", from: mac) } }
    let configuration = DebugConfiguration.androidApp(folder: project, device: environment["STUDIO_ANDROID_DEVICE"]).onMacCopy(copy, of: project)
    let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [file: [13]])
    var thread: Int?
    var output = ""
    for await event in session.events {
        if event.name == "output" { output += event.body["output"]?.stringValue ?? "" }
        if event.name == "stopped", event.body["reason"]?.stringValue != "entry" { thread = event.body["threadId"]?.intValue; break }
        if event.name == "terminated" { break }
    }
    let stopped = try #require(thread, "never stopped: \(output.suffix(3000))")
    let top = try #require(try await session.stackTrace(thread: stopped).first)
    #expect(top.line == 13 && top.path == file, "stopped at \(top.line) in \(top.path ?? "?")")
    var values: [String: String] = [:]
    for scope in try await session.scopes(frame: top.id).prefix(2) {
        for variable in try await session.variables(scope.reference) where values[variable.name] == nil { values[variable.name] = variable.value }
    }
    #expect(values["count"] == "11", "the change made elsewhere: \(values)")
    await session.stop()
}
}
