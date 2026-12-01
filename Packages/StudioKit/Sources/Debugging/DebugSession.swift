import AgentKit
import Environments
import Foundation
import Synchronization

public struct DebugThread: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
}

public struct DebugFrame: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    /// The file as the adapter names it, after its path mappings: a path on the host.
    public let path: String?
    public let line: Int
    public let column: Int
}

public struct DebugScope: Hashable, Sendable {
    public let name: String
    public let reference: Int
    public let expensive: Bool
}

public struct DebugVariable: Identifiable, Hashable, Sendable {
    public let name: String
    public let value: String
    public let type: String?
    /// Non-zero when it has children to ask for.
    public let reference: Int
    public var id: String { "\(name)#\(reference)#\(value)" }
}

public struct DebugBreakpoint: Hashable, Sendable {
    public let line: Int
    public let verified: Bool
    public let message: String?
}

/// One debugging session: the adapter started or reached on the project's host, the program launched or joined
/// with the breakpoints set, then stepping and inspecting while it is stopped.
public actor DebugSession {
    public let configuration: DebugConfiguration
    /// The adapter's events — `stopped`, `continued`, `output`, `terminated`, `exited`… — and, as `output`
    /// events of category `console`, what AI Studio and the adapter process say about the session.
    public nonisolated let events: AsyncStream<DAPEvent>
    private let sink: AsyncStream<DAPEvent>.Continuation
    /// The adapter's first session.
    private let root: DAPClient
    /// Where requests about the program go: the root, or the child session an adapter like js-debug opened for
    /// the program itself.
    private var client: DAPClient
    private var children: [DAPClient] = []
    private let channel: any DAPChannel
    /// Opens another connection to the adapter, for a child session; nil for an adapter on standard input.
    private let reconnect: (@Sendable () async throws -> any DAPChannel)?
    private var server: RunningCommand?
    private var capabilities: JSONValue = .null
    private var breakpoints: [String: [Int]] = [:]
    private var initializedClients: Set<ObjectIdentifier> = []
    private var initializing: [ObjectIdentifier: CheckedContinuation<Void, any Error>] = [:]
    private var launchFailures: [ObjectIdentifier: any Error] = [:]
    /// The adapter's latest output, added to a launch error that says to look at the console.
    private var recentOutput = ""

    /// Hands the adapter's requests to the session, made after the client that receives them.
    private final class Reverse: Sendable {
        let session = Mutex<DebugSession?>(nil)
        func handle(_ command: String, _ arguments: JSONValue) async -> JSONValue? {
            guard let session = session.withLock({ $0 }) else { return nil }
            return await session.reverse(command, arguments)
        }
    }

    private init(configuration: DebugConfiguration, channel: any DAPChannel, server: RunningCommand?,
                 reconnect: (@Sendable () async throws -> any DAPChannel)?) {
        self.configuration = configuration
        self.channel = channel
        self.server = server
        self.reconnect = reconnect
        let reverse = Reverse()
        root = DAPClient(channel: channel) { await reverse.handle($0, $1) }
        client = root
        (events, sink) = AsyncStream.makeStream(of: DAPEvent.self)
        reverse.session.withLock { $0 = self }
    }

    /// Starts the adapter, launches or attaches, sets `breakpoints` (lines by file path on the host) and lets the
    /// program run.
    public static func start(
        _ configuration: DebugConfiguration, on host: any ProjectHost, onMac: Bool, breakpoints: [String: [Int]]
    ) async throws -> DebugSession {
        var configuration = configuration
        // Native programs on Linux go to GDB where it has its DAP server (14 and later): LLDB's server fails in
        // a sandbox's VM, and GDB is Linux's own debugger.
        if !onMac, DebugAdapters.nativeTypes.contains(configuration.type), configuration.request == "launch",
           let probe = try? await host.run("gdb --version 2>/dev/null | head -1", in: "/", timeout: .seconds(20)),
           let major = probe.output.firstMatch(of: /GNU gdb .*?\b(\d+)\.\d+/).flatMap({ Int($0.1) }), major >= 14 {
            configuration = configuration.retyped("gdb")
        }
        let start = try DebugAdapters.start(for: configuration, onMac: onMac)
        var server: RunningCommand?
        var serverLog = ""
        if let prepare = configuration.prepare {
            let built = try await host.run(prepare, in: configuration.folder, timeout: .seconds(900))
            let output = String(built.output.suffix(6000))
            guard built.status == 0, !built.timedOut else {
                throw DAPError(String(localized: "The build before debugging failed:") + "\n" + output)
            }
            serverLog = output.isEmpty || output.hasSuffix("\n") ? output : output + "\n"
            configuration = configuration.filled(fromPrepared: built.output)
        }
        let channel: any DAPChannel
        var reconnect: (@Sendable () async throws -> any DAPChannel)?
        switch start {
        case .stdio(let command):
            channel = try ProcessChannel(host.launch(command, in: configuration.folder))
        case .server(let command):
            let running = host.start(command, in: configuration.folder)
            server = running
            var port: Int?
            var iterator = running.events.makeAsyncIterator()
            let deadline = ContinuousClock.now + .seconds(60)
            while port == nil, ContinuousClock.now < deadline, let event = await iterator.next() {
                switch event {
                case .output(let text):
                    serverLog += text
                    port = DebugAdapters.listeningPort(in: serverLog)
                case .exited, .failed:
                    throw DAPError(serverLog.isEmpty ? String(localized: "The debug adapter stopped at once.") : serverLog)
                }
            }
            guard let port else { running.stop(); throw DAPError(String(localized: "The debug adapter didn’t say where it listens.\n\(serverLog)")) }
            channel = try await connect(to: "127.0.0.1", port: port, on: host)
            reconnect = { try await connect(to: "127.0.0.1", port: port, on: host) }
        case .connect(let address, let port):
            channel = try await connect(to: address, port: port, on: host)
            reconnect = { try await connect(to: address, port: port, on: host) }
        }
        let session = DebugSession(configuration: configuration, channel: channel, server: server, reconnect: reconnect)
        await session.forwardEvents(serverLog: serverLog)
        do {
            try await session.begin(breakpoints: breakpoints)
        } catch {
            // Give the output a moment to arrive; it usually says why.
            try? await Task.sleep(for: .milliseconds(300))
            let output = await session.recentOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            await session.stop()
            throw output.isEmpty ? error : DAPError(error.localizedDescription + "\n" + output)
        }
        return session
    }

    private static func connect(to address: String, port: Int, on host: any ProjectHost) async throws -> any DAPChannel {
        if let tunnel = host.tunnel(to: address, port: port) { return try ProcessChannel(tunnel) }
        return try await SocketChannel.connect(host: address, port: port)
    }

    private func forwardEvents(serverLog: String) {
        if !serverLog.isEmpty { console(serverLog) }
        Task { [root, sink] in
            await self.forward(root)
            sink.finish()
        }
        Task { [channel] in
            for await text in channel.diagnostics { self.console(text) }
        }
        if let server {
            Task {
                for await event in server.events {
                    if case .output(let text) = event { self.console(text) }
                }
            }
        }
    }

    /// Passes on a session's events, until its adapter connection ends.
    private func forward(_ client: DAPClient) async {
        let id = ObjectIdentifier(client)
        for await event in client.events {
            if event.name == "initialized" { markInitialized(id) }
            if event.name == "output", let text = event.body["output"]?.stringValue { remember(text) }
            // A child's end is the program's; the root then ends too.
            sink.yield(event)
        }
    }

    // MARK: The adapter's requests

    private func reverse(_ command: String, _ arguments: JSONValue) -> JSONValue? {
        switch command {
        case "startDebugging":
            // Answered at once; the child session starts on its own connection.
            guard reconnect != nil else { return nil }
            Task { await self.startChild(arguments) }
            return .object([:])
        default:
            return nil
        }
    }

    /// js-debug's way: each program it debugs — a Node process, a page, a worker — is a session of its own,
    /// started like the first on a new connection with the configuration it hands over (`__pendingTargetId`).
    private func startChild(_ arguments: JSONValue) async {
        guard let reconnect else { return }
        do {
            let child = DAPClient(channel: try await reconnect())
            children.append(child)
            Task { await self.forward(child) }
            // The program's own session takes the requests from now on — already when it first stops, which can
            // be before `begin` returns.
            client = child
            let request = arguments["request"]?.stringValue ?? "launch"
            try await begin(child, request: request, arguments: arguments["configuration"] ?? .object([:]), breakpoints: breakpoints)
        } catch {
            console(String(localized: "A child debug session didn’t start: \(error.localizedDescription)") + "\n")
        }
    }

    private func remember(_ text: String) {
        recentOutput = String((recentOutput + text).suffix(4000))
    }

    private func console(_ text: String) {
        remember(text)
        sink.yield(DAPEvent(name: "output", body: .object(["category": .string("console"), "output": .string(text)])))
    }

    private func markInitialized(_ id: ObjectIdentifier) {
        initializedClients.insert(id)
        initializing.removeValue(forKey: id)?.resume()
    }

    private func failLaunch(_ id: ObjectIdentifier, _ error: any Error) {
        launchFailures[id] = error
        initializing.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func begin(breakpoints: [String: [Int]]) async throws {
        self.breakpoints = breakpoints
        try await begin(root, request: configuration.request, arguments: DebugAdapters.requestArguments(configuration), breakpoints: breakpoints)
    }

    /// `initialize`, `launch` or `attach`, the breakpoints, `configurationDone` — on the root or a child.
    private func begin(_ client: DAPClient, request: String, arguments: JSONValue, breakpoints: [String: [Int]]) async throws {
        let id = ObjectIdentifier(client)
        let capabilities = try await client.request("initialize", .object([
            "clientID": .string("ai-studio"), "clientName": .string("AI Studio"),
            "adapterID": .string(DebugAdapters.adapterID(configuration.type)),
            "pathFormat": .string("path"), "linesStartAt1": .bool(true), "columnsStartAt1": .bool(true),
            "supportsVariableType": .bool(true), "supportsRunInTerminalRequest": .bool(false), "locale": .string("en"),
        ]), timeout: .seconds(120))
        if client === root { self.capabilities = capabilities }
        // Some adapters answer `launch` only after `configurationDone`, so it waits while the breakpoints go in.
        let launch = try await client.send(request, arguments)
        let launchResult = Task { [client] in try await client.response(to: launch) }
        Task {
            do { _ = try await launchResult.value } catch { self.failLaunch(id, error) }
        }
        try await waitForInitialized(id)
        for (path, lines) in breakpoints where !lines.isEmpty {
            _ = try? await setBreakpoints(path, lines: lines, on: client)
        }
        if capabilities["exceptionBreakpointFilters"] != nil {
            _ = try? await client.request("setExceptionBreakpoints", .object(["filters": .array([])]))
        }
        if capabilities["supportsConfigurationDoneRequest"] == .bool(true) {
            try await client.request("configurationDone")
        }
        _ = try await launchResult.value
    }

    private func waitForInitialized(_ id: ObjectIdentifier) async throws {
        if initializedClients.contains(id) { return }
        if let failure = launchFailures[id] { throw failure }
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            self.failLaunch(id, DAPError(String(localized: "The debug adapter didn’t get ready in a minute.")))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { initializing[id] = $0 }
    }

    // MARK: While it runs

    @discardableResult
    public func setBreakpoints(_ path: String, lines: [Int]) async throws -> [DebugBreakpoint] {
        breakpoints[path] = lines.isEmpty ? nil : lines
        return try await setBreakpoints(path, lines: lines, on: client)
    }

    private func setBreakpoints(_ path: String, lines: [Int], on client: DAPClient) async throws -> [DebugBreakpoint] {
        let body = try await client.request("setBreakpoints", .object([
            "source": .object(["path": .string(path), "name": .string((path as NSString).lastPathComponent)]),
            "breakpoints": .array(lines.map { .object(["line": .number(Double($0))]) }),
            "lines": .array(lines.map { .number(Double($0)) }),
        ]))
        return (body["breakpoints"]?.arrayValue ?? []).enumerated().map { index, item in
            DebugBreakpoint(
                line: item["line"]?.intValue ?? (index < lines.count ? lines[index] : 0),
                verified: item["verified"] == .bool(true), message: item["message"]?.stringValue
            )
        }
    }

    public func threads() async throws -> [DebugThread] {
        try await client.request("threads")["threads"]?.arrayValue?.compactMap { item in
            item["id"]?.intValue.map { DebugThread(id: $0, name: item["name"]?.stringValue ?? "") }
        } ?? []
    }

    public func stackTrace(thread: Int, levels: Int = 64) async throws -> [DebugFrame] {
        let body = try await client.request("stackTrace", .object(["threadId": .number(Double(thread)), "startFrame": .number(0), "levels": .number(Double(levels))]))
        return (body["stackFrames"]?.arrayValue ?? []).compactMap { item in
            guard let id = item["id"]?.intValue else { return nil }
            return DebugFrame(
                id: id, name: item["name"]?.stringValue ?? "", path: item["source"]?["path"]?.stringValue,
                line: item["line"]?.intValue ?? 0, column: item["column"]?.intValue ?? 0
            )
        }
    }

    public func scopes(frame: Int) async throws -> [DebugScope] {
        try await client.request("scopes", .object(["frameId": .number(Double(frame))]))["scopes"]?.arrayValue?.compactMap { item in
            guard let name = item["name"]?.stringValue, let reference = item["variablesReference"]?.intValue else { return nil }
            // Registers open only when asked, as VS Code does: reading them all can fail (GDB in a VM on an M4,
            // whose SME registers the VM won't give) and they are seldom what is looked for.
            let registers = item["presentationHint"]?.stringValue == "registers" || name == "Registers"
            return DebugScope(name: name, reference: reference, expensive: item["expensive"] == .bool(true) || registers)
        } ?? []
    }

    public func variables(_ reference: Int) async throws -> [DebugVariable] {
        try await client.request("variables", .object(["variablesReference": .number(Double(reference))]))["variables"]?.arrayValue?.compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            return DebugVariable(
                name: name, value: item["value"]?.stringValue ?? "", type: item["type"]?.stringValue,
                reference: item["variablesReference"]?.intValue ?? 0
            )
        } ?? []
    }

    /// A request of the adapter's own, such as Flutter's `hotReload` and `hotRestart`.
    public func custom(_ command: String, _ arguments: JSONValue = .object([:])) async throws {
        _ = try await client.request(command, arguments, timeout: .seconds(120))
    }

    /// Evaluates an expression in a frame, as the debug console does.
    public func evaluate(_ expression: String, frame: Int?) async throws -> String {
        var arguments: [String: JSONValue] = ["expression": .string(expression), "context": .string("repl")]
        if let frame { arguments["frameId"] = .number(Double(frame)) }
        return try await client.request("evaluate", .object(arguments))["result"]?.stringValue ?? ""
    }

    public enum Step: String, Sendable {
        case `continue`, next, stepIn, stepOut, pause
    }

    public func step(_ step: Step, thread: Int) async throws {
        try await client.request(step.rawValue, .object(["threadId": .number(Double(thread))]))
    }

    /// Ends the session: a launched program is stopped, an attached one keeps running.
    public func stop() async {
        let terminate = configuration.request == "launch"
        _ = try? await withTimeout(.seconds(3)) { [root] in
            try await root.request("disconnect", .object(["terminateDebuggee": .bool(terminate), "restart": .bool(false)]))
        }
        for child in children { child.close() }
        root.close()
        server?.stop()
        server = nil
    }

    private func withTimeout<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw DAPError("Timed out.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
