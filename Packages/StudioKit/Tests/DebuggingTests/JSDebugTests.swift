import AgentKit
@testable import Debugging
import Environments
import Foundation
import Testing

@Suite struct JSDebugTests {
    @Test(.timeLimit(.minutes(1)))
    func cancelWhileWaitingForInitialized() async throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fake_js_debug.py").path(percentEncoded: false)
        let server = LocalHost().start("exec python3 -u \(script)", in: NSTemporaryDirectory())
        defer { server.stop() }
        var events = server.events.makeAsyncIterator()
        var output = ""
        while DebugAdapters.listeningPort(in: output) == nil, let event = await events.next() {
            guard case .output(let text) = event else { break }
            output += text
        }
        let port = try #require(DebugAdapters.listeningPort(in: output))
        let configuration = DebugConfiguration(name: "Delayed", type: "node", request: "launch",
            arguments: .object(["debugServer": .number(Double(port)), "holdLaunch": .bool(true)]), workspace: "/app")
        let start = Task { try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: [:]) }
        defer { start.cancel() }
        while !output.contains("launch pending"), let event = await events.next() {
            guard case .output(let text) = event else { break }
            output += text
        }
        try #require(output.contains("launch pending"))
        start.cancel()
        do {
            let session = try await start.value
            await session.stop()
            Issue.record("Cancelled adapter launched")
        } catch is CancellationError {}
    }

    @Test func javaScriptGoesToJSDebugUnderItsOwnNames() throws {
        let node = DebugConfiguration(name: "App", type: "node", request: "launch", arguments: .object(["program": .string("index.js")]), workspace: "/repo")
        guard case .server(let command) = try DebugAdapters.start(for: node, onMac: true) else { Issue.record("not a server"); return }
        #expect(command.hasSuffix("exec node \"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio/js-debug-\(JSDebug.version)\"/js-debug/src/dapDebugServer.js 0 127.0.0.1"))
        #expect(command.contains("curl -fsSL https://github.com/microsoft/vscode-js-debug/releases/download/v\(JSDebug.version)/"))
        #expect(DebugAdapters.adapterID("node") == "pwa-node")
        let arguments = DebugAdapters.requestArguments(node)
        #expect(arguments["type"] == .string("pwa-node"))
        #expect(arguments["cwd"] == .string("/repo"))
        #expect(DebugAdapters.requestArguments(DebugConfiguration(name: "Web", type: "chrome", request: "launch", arguments: .object([:]), workspace: "/repo"))["type"] == .string("pwa-chrome"))
        #expect(DebugAdapters.listeningPort(in: "Fetching js-debug 1.140.1…\nDebug server listening at 127.0.0.1:61234\n") == 61234)
    }

    /// The command as a shell runs it, with js-debug already in the cache: a stand-in server prints its port.
    @Test func theServerCommandStartsTheCachedCopy() async throws {
        let cache = FileManager.default.temporaryDirectory.appending(path: "jscache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let src = cache.appending(path: "ai-studio/js-debug-\(JSDebug.version)/js-debug/src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "console.log(`Debug server listening at ${process.argv[3]}:${process.argv[2] === '0' ? 50123 : 1}`)"
            .write(to: src.appending(path: "dapDebugServer.js"), atomically: true, encoding: .utf8)
        guard case .server(let command) = try DebugAdapters.start(for: DebugConfiguration(name: "A", type: "pwa-node", request: "launch", arguments: .object([:]), workspace: "/"), onMac: true) else { return }
        let result = try await LocalHost().run("export XDG_CACHE_HOME=\(cache.path(percentEncoded: false)); " + command, in: NSTemporaryDirectory(), timeout: .seconds(30))
        #expect(DebugAdapters.listeningPort(in: result.output) == 50123, "\(result.output)")
        #expect(!result.output.contains("Fetching"))
    }

    @Test func aScriptIsDebuggedUnderNode() throws {
        let script = try #require(DebugConfiguration.script("/repo/src/server.ts"))
        #expect(script.type == "pwa-node" && script.folder == "/repo/src")
        #expect(script.arguments["program"] == .string("/repo/src/server.ts"))
        #expect(DebugConfiguration.script("/repo/main.go") == nil)
    }

    @Test func debugServerJoinsARunningAdapter() throws {
        let configuration = DebugConfiguration(name: "Go", type: "go", request: "launch", arguments: .object(["debugServer": .number(4711)]), workspace: "/repo")
        #expect(try DebugAdapters.start(for: configuration, onMac: true) == .connect(address: "127.0.0.1", port: 4711))
        #expect(DebugAdapters.requestArguments(DebugConfiguration(name: "N", type: "node", request: "launch", arguments: .object(["debugServer": .number(4711)]), workspace: "/r"))["debugServer"] == nil)
    }

    /// The program's own session, which the adapter asks for with `startDebugging`, gets the breakpoints and the
    /// requests about the program.
    @Test(.timeLimit(.minutes(1)))
    func aChildSessionTakesOverTheProgram() async throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fake_js_debug.py").path(percentEncoded: false)
        let server = LocalHost().start("exec python3 -u \(script)", in: NSTemporaryDirectory())
        defer { server.stop() }
        var port: Int?
        var log = ""
        for await event in server.events {
            guard case .output(let text) = event else { break }
            log += text
            if let found = DebugAdapters.listeningPort(in: log) { port = found; break }
        }
        let configuration = DebugConfiguration(
            name: "App", type: "node", request: "launch",
            arguments: .object(["program": .string("/app/index.ts"), "debugServer": .number(Double(try #require(port)))]), workspace: "/app"
        )
        let session = try await DebugSession.start(configuration, on: LocalHost(), onMac: true, breakpoints: ["/app/index.ts": [12]])
        for await event in session.events where event.name == "stopped" { break }

        let threads = try await session.threads()
        #expect(threads.map(\.name) == ["main"])
        let frames = try await session.stackTrace(thread: 1)
        #expect(frames.first?.path == "/app/index.ts" && frames.first?.line == 12)
        let scopes = try await session.scopes(frame: 10)
        #expect(try await session.variables(scopes[0].reference).first?.value == "42")
        #expect(try await session.evaluate("total * 2", frame: 10) == "84")
        #expect(try await session.evaluate("rootType", frame: 10) == "pwa-node")
        async let first: Void = session.stop()
        async let second: Void = session.stop()
        _ = await (first, second)
    }
}
