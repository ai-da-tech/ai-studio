import AgentKit
import Environments
import Foundation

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
    private let client: DAPClient
    private let channel: any DAPChannel
    private var server: RunningCommand?
    private var capabilities: JSONValue = .null
    private var initialized: CheckedContinuation<Void, any Error>?
    private var isInitialized = false
    private var launchFailure: (any Error)?
    /// The adapter's latest output, added to a launch error that says to look at the console.
    private var recentOutput = ""

    private init(configuration: DebugConfiguration, channel: any DAPChannel, server: RunningCommand?) {
        self.configuration = configuration
        self.channel = channel
        self.server = server
        client = DAPClient(channel: channel)
        (events, sink) = AsyncStream.makeStream(of: DAPEvent.self)
    }

    /// Starts the adapter, launches or attaches, sets `breakpoints` (lines by file path on the host) and lets the
    /// program run.
    public static func start(
        _ configuration: DebugConfiguration, on host: any ProjectHost, onMac: Bool, breakpoints: [String: [Int]]
    ) async throws -> DebugSession {
        let start = try DebugAdapters.start(for: configuration, onMac: onMac)
        var server: RunningCommand?
        var serverLog = ""
        let channel: any DAPChannel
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
        case .connect(let address, let port):
            channel = try await connect(to: address, port: port, on: host)
        }
        let session = DebugSession(configuration: configuration, channel: channel, server: server)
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
        Task { [client, sink] in
            for await event in client.events {
                if event.name == "initialized" { self.markInitialized() }
                if event.name == "output", let text = event.body["output"]?.stringValue { self.remember(text) }
                sink.yield(event)
            }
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

    private func remember(_ text: String) {
        recentOutput = String((recentOutput + text).suffix(4000))
    }

    private func console(_ text: String) {
        remember(text)
        sink.yield(DAPEvent(name: "output", body: .object(["category": .string("console"), "output": .string(text)])))
    }

    private func markInitialized() {
        isInitialized = true
        initialized?.resume()
        initialized = nil
    }

    private func failLaunch(_ error: any Error) {
        launchFailure = error
        initialized?.resume(throwing: error)
        initialized = nil
    }

    private func begin(breakpoints: [String: [Int]]) async throws {
        capabilities = try await client.request("initialize", .object([
            "clientID": .string("ai-studio"), "clientName": .string("AI Studio"),
            "adapterID": .string(DebugAdapters.adapterID(configuration.type)),
            "pathFormat": .string("path"), "linesStartAt1": .bool(true), "columnsStartAt1": .bool(true),
            "supportsVariableType": .bool(true), "supportsRunInTerminalRequest": .bool(false), "locale": .string("en"),
        ]), timeout: .seconds(120))
        // Some adapters answer `launch` only after `configurationDone`, so it waits while the breakpoints go in.
        let launch = try await client.send(configuration.request, DebugAdapters.requestArguments(configuration))
        let launchResult = Task { [client] in try await client.response(to: launch) }
        Task {
            do { _ = try await launchResult.value } catch { self.failLaunch(error) }
        }
        try await waitForInitialized()
        for (path, lines) in breakpoints where !lines.isEmpty {
            _ = try? await setBreakpoints(path, lines: lines)
        }
        if capabilities["exceptionBreakpointFilters"] != nil {
            _ = try? await client.request("setExceptionBreakpoints", .object(["filters": .array([])]))
        }
        if capabilities["supportsConfigurationDoneRequest"] == .bool(true) {
            try await client.request("configurationDone")
        }
        _ = try await launchResult.value
    }

    private func waitForInitialized() async throws {
        if isInitialized { return }
        if let launchFailure { throw launchFailure }
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            self.failLaunch(DAPError(String(localized: "The debug adapter didn’t get ready in a minute.")))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { initialized = $0 }
    }

    // MARK: While it runs

    @discardableResult
    public func setBreakpoints(_ path: String, lines: [Int]) async throws -> [DebugBreakpoint] {
        let body = try await client.request("setBreakpoints", .object([
            "source": .object(["path": .string(path), "name": .string((path as NSString).lastPathComponent)]),
            "breakpoints": .array(lines.map { .object(["line": .number(Double($0))]) }),
            "lines": .array(lines.map { .number(Double($0)) }),
        ]))
        return (body["breakpoints"]?.arrayValue ?? []).enumerated().map { index, item in
            DebugBreakpoint(
                line: item["line"]?.numberValue.map(Int.init) ?? (index < lines.count ? lines[index] : 0),
                verified: item["verified"] == .bool(true), message: item["message"]?.stringValue
            )
        }
    }

    public func threads() async throws -> [DebugThread] {
        try await client.request("threads")["threads"]?.arrayValue?.compactMap { item in
            item["id"]?.numberValue.map { DebugThread(id: Int($0), name: item["name"]?.stringValue ?? "") }
        } ?? []
    }

    public func stackTrace(thread: Int, levels: Int = 64) async throws -> [DebugFrame] {
        let body = try await client.request("stackTrace", .object(["threadId": .number(Double(thread)), "startFrame": .number(0), "levels": .number(Double(levels))]))
        return (body["stackFrames"]?.arrayValue ?? []).compactMap { item in
            guard let id = item["id"]?.numberValue else { return nil }
            return DebugFrame(
                id: Int(id), name: item["name"]?.stringValue ?? "", path: item["source"]?["path"]?.stringValue,
                line: item["line"]?.numberValue.map(Int.init) ?? 0, column: item["column"]?.numberValue.map(Int.init) ?? 0
            )
        }
    }

    public func scopes(frame: Int) async throws -> [DebugScope] {
        try await client.request("scopes", .object(["frameId": .number(Double(frame))]))["scopes"]?.arrayValue?.compactMap { item in
            guard let name = item["name"]?.stringValue, let reference = item["variablesReference"]?.numberValue else { return nil }
            return DebugScope(name: name, reference: Int(reference), expensive: item["expensive"] == .bool(true))
        } ?? []
    }

    public func variables(_ reference: Int) async throws -> [DebugVariable] {
        try await client.request("variables", .object(["variablesReference": .number(Double(reference))]))["variables"]?.arrayValue?.compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            return DebugVariable(
                name: name, value: item["value"]?.stringValue ?? "", type: item["type"]?.stringValue,
                reference: item["variablesReference"]?.numberValue.map(Int.init) ?? 0
            )
        } ?? []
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
        _ = try? await withTimeout(.seconds(3)) { [client] in
            try await client.request("disconnect", .object(["terminateDebuggee": .bool(terminate), "restart": .bool(false)]))
        }
        client.close()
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
