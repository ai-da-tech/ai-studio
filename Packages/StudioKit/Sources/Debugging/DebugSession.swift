import AgentKit
import Environments
import Foundation
import LanguageServers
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

/// A breakpoint as the user set it: a line, and optionally a condition, a hit count, or a message to log
/// instead of stopping (a logpoint; `{expression}` in it is filled in by the adapter).
public struct SourceBreakpoint: Hashable, Sendable, Codable {
    public var line: Int
    public var condition: String?
    public var hitCondition: String?
    public var logMessage: String?

    public init(line: Int, condition: String? = nil, hitCondition: String? = nil, logMessage: String? = nil) {
        self.line = line
        self.condition = condition
        self.hitCondition = hitCondition
        self.logMessage = logMessage
    }
}

/// An exception breakpoint an adapter offers: "Raised Exceptions", "Uncaught Exceptions"…
public struct ExceptionFilter: Hashable, Sendable, Identifiable {
    public let filter: String
    public let label: String
    public let description: String?
    /// Whether the adapter turns it on by default.
    public let isDefault: Bool
    public var id: String { filter }
}

public struct DebugBreakpoint: Hashable, Sendable {
    public let line: Int
    public let verified: Bool
    public let message: String?
}

/// One debugging session: the adapter started or reached on the project's host, the program launched or joined
/// with the breakpoints set, then stepping and inspecting while it is stopped.
public actor DebugSession {
    /// Race the deadline against the stream itself. A silent adapter never emits a next event.
    static func startupOutput(_ events: AsyncStream<RunEvent>, timeout: Duration,
                              ready: @escaping @Sendable (String) -> Bool) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var log = ""
                for await event in events {
                    try Task.checkCancellation()
                    guard case .output(let chunk) = event else { break }
                    log += chunk
                    if log.utf8.count > 131_072 { log = String(log.suffix(65_536)) }
                    if ready(log) { break }
                }
                try Task.checkCancellation()
                return log
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw DAPError(String(localized: "Timed out waiting for debugger startup."))
            }
            defer { group.cancelAll() }
            return try await group.next() ?? ""
        }
    }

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
    /// Paths as the program knows them, for an adapter that doesn't map them itself.
    private let sourceMap: SourceMap
    private var breakpoints: [String: [SourceBreakpoint]] = [:]
    /// The exception filters turned on; nil until the user picks, which leaves the adapter's defaults.
    private var exceptions: [String]?
    private var initializedClients: Set<ObjectIdentifier> = []
    private var initializing: [ObjectIdentifier: CheckedContinuation<Void, any Error>] = [:]
    private var launchFailures: [ObjectIdentifier: any Error] = [:]
    /// The adapter's latest output, added to a launch error that says to look at the console.
    private var recentOutput = ""

    /// Hands the adapter's requests to the session, made after the client that receives them. It holds the session
    /// weakly: the session holds the client, which holds this, and a strong hold kept every finished session.
    private final class Reverse: Sendable {
        struct Weak { weak var session: DebugSession? }
        let session = Mutex(Weak())
        func handle(_ command: String, _ arguments: JSONValue) async -> JSONValue? {
            guard let session = session.withLock({ $0.session }) else { return nil }
            return await session.reverse(command, arguments)
        }
    }

    private init(configuration: DebugConfiguration, channel: any DAPChannel, server: RunningCommand?,
                 reconnect: (@Sendable () async throws -> any DAPChannel)?) {
        self.configuration = configuration
        sourceMap = SourceMap(configuration)
        self.channel = channel
        self.server = server
        self.reconnect = reconnect
        let reverse = Reverse()
        root = DAPClient(channel: channel) { await reverse.handle($0, $1) }
        client = root
        (events, sink) = AsyncStream.makeStream(of: DAPEvent.self)
        reverse.session.withLock { $0.session = self }
    }

    /// Starts the adapter, launches or attaches, sets `breakpoints` (lines by file path on the host) and lets the
    /// program run.
    public static func start(
        _ configuration: DebugConfiguration, on host: any ProjectHost, onMac: Bool, breakpoints: [String: [Int]]
    ) async throws -> DebugSession {
        try await start(configuration, on: host, onMac: onMac, sourceBreakpoints: breakpoints.mapValues { $0.map { SourceBreakpoint(line: $0) } })
    }

    /// As `start(_:on:onMac:breakpoints:)`, with conditions and logpoints, and the exception filters to turn on
    /// (nil for the adapter's defaults).
    public static func start(
        _ configuration: DebugConfiguration, on host: any ProjectHost, onMac: Bool, sourceBreakpoints breakpoints: [String: [SourceBreakpoint]],
        exceptions: [String]? = nil
    ) async throws -> DebugSession {
        var configuration = configuration
        try Task.checkCancellation()
        // Native programs on Linux go to GDB where it has its DAP server (14 and later): LLDB's server fails in
        // a sandbox's VM, and GDB is Linux's own debugger.
        // Swift goes to Swift's LLDB through gdbserver where LLDB's own server can't start programs — a VM that
        // advertises SME — so its values show, as GDB doesn't know Swift's.
        if !onMac, DebugAdapters.nativeTypes.contains(configuration.type), configuration.request == "launch", configuration.isSwift,
           configuration.background == nil,
           let probe = try? await host.run("grep -qw sme /proc/cpuinfo && command -v gdbserver && command -v swift", in: "/", timeout: .seconds(20)),
           probe.status == 0 {
            configuration = configuration.underGDBServer()
        }
        if !onMac, DebugAdapters.nativeTypes.contains(configuration.type), configuration.request == "launch",
           let probe = try? await host.run("gdb --version 2>/dev/null | head -1", in: "/", timeout: .seconds(20)),
           let major = probe.output.firstMatch(of: /GNU gdb .*?\b(\d+)\.\d+/).flatMap({ Int($0.1) }), major >= 14 {
            configuration = configuration.retyped("gdb")
        }
        let start = try DebugAdapters.start(for: configuration, onMac: onMac)
        var server: RunningCommand?
        var languageServer: LanguageServer?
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
        try Task.checkCancellation()
        // A Flutter web app where there's no browser: Chrome on this Mac, or the host's Chromium, through a bridge.
        var bridge: BrowserBridge?
        if !onMac, let mode = BrowserBridge.mode(for: configuration) {
            let started = try await BrowserBridge.start(on: host, mode: mode)
            bridge = started
            configuration = configuration.throughBridge(chrome: started.wrapper)
        }
        configuration = configuration.forFlutterAdapter()
        var background: RunningCommand?
        var opened: (any DAPChannel)?
        var reconnect: (@Sendable () async throws -> any DAPChannel)?
        // The program to join starts once the adapter is up — Java's after its server has imported the project, as Gradle's
        // import would wait for the build the program holds — and goes if the debugging doesn't come.
        do {
            try Task.checkCancellation()
            switch start {
            case .stdio(let command):
                opened = try ProcessChannel(host.launch(command, in: configuration.folder), label: "DAP · " + configuration.type)
            case .server(let command):
                let running = host.start(command, in: configuration.folder)
                server = running
                serverLog += try await startupOutput(running.events, timeout: .seconds(60)) {
                    DebugAdapters.listeningPort(in: $0) != nil
                }
                guard let port = DebugAdapters.listeningPort(in: serverLog) else {
                    throw DAPError(String(localized: "The debug adapter didn’t say where it listens.\n\(serverLog)"))
                }
                opened = try await connect(to: "127.0.0.1", port: port, on: host)
                reconnect = { try await connect(to: "127.0.0.1", port: port, on: host) }
            case .connect(let address, let port):
                opened = try await connect(to: address, port: port, on: host)
                reconnect = { try await connect(to: address, port: port, on: host) }
            case .java:
                serverLog += String(localized: "Starting Java’s language server, which imports and builds the project…") + "\n"
                let started = try await JavaDebugging.start(configuration, on: host)
                languageServer = started.server
                configuration = started.configuration
                opened = try await connect(to: "127.0.0.1", port: started.port, on: host)
            case .kotlin:
                serverLog += String(localized: "Starting Kotlin’s language server, which imports the project…") + "\n"
                let started = try await KotlinDebugging.start(configuration, on: host)
                languageServer = started.server
                configuration = started.configuration
                opened = try await connect(to: "127.0.0.1", port: started.port, on: host)
            }
            try Task.checkCancellation()
            if let command = configuration.background {
                let running = host.start(command, in: configuration.folder)
                background = running
                let said = try await startupOutput(running.events, timeout: .seconds(900)) { $0.contains("@ai-studio:ready") }
                guard said.contains("@ai-studio:ready") else {
                    throw DAPError(String(localized: "The program to debug ended before the debugger could join it:") + "\n" + String(said.suffix(6000)))
                }
                configuration = configuration.filled(fromPrepared: said)
                serverLog += said.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("@ai-studio:") }.joined(separator: "\n")
            }
        } catch {
            bridge?.stop()
            background?.stop()
            server?.stop()
            await languageServer?.stop()
            opened?.close()
            throw error
        }
        guard let channel = opened else { bridge?.stop(); throw DAPError(String(localized: "The debug adapter didn’t start.")) }
        let session = DebugSession(configuration: configuration, channel: channel, server: server ?? background, reconnect: reconnect)
        // A dev server beside an adapter server of its own (js-debug's for Chrome) goes when the session does too.
        if server != nil { await session.keep(background: background) }
        await session.keep(languageServer)
        await session.keep(bridge)
        await session.forwardEvents(serverLog: serverLog)
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await session.begin(breakpoints: breakpoints, exceptions: exceptions)
                try Task.checkCancellation()
            } onCancel: {
                Task { await session.stop() }
            }
        } catch {
            // Give the output a moment to arrive; it usually says why.
            try? await Task.sleep(for: .milliseconds(300))
            let output = await session.recentOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            await session.stop()
            try Task.checkCancellation()
            var message = error.localizedDescription + (output.isEmpty ? "" : "\n" + output)
            // LLDB's server crashes in the Linux VM of a Mac with SME (M4 and later): the VM advertises the
            // registers but won't give them. GDB (the native kit) debugs C, C++ and Rust; Swift goes through the
            // native kit's gdbserver to Swift's LLDB.
            if !onMac, configuration.type != "gdb", configuration.request == "launch", DebugAdapters.nativeTypes.contains(configuration.type) {
                message += "\n\n" + String(localized: "LLDB can’t start programs in this Linux VM: on a Mac with an M4 or later chip its server crashes on registers the VM doesn’t give. C, C++ and Rust debug with GDB, and Swift through gdbserver, both from the native kit — add it to the sandbox, or make the sandbox again if its native kit is older and lacks gdbserver.")
            }
            throw DAPError(message)
        }
        return session
    }

    private static func connect(to address: String, port: Int, on host: any ProjectHost) async throws -> any DAPChannel {
        if let tunnel = host.tunnel(to: address, port: port) { return try ProcessChannel(tunnel) }
        return try await SocketChannel.connect(host: address, port: port)
    }

    private func forwardEvents(serverLog: String) {
        if !serverLog.isEmpty { console(serverLog) }
        forwarding += 1
        Task { [root] in await self.forward(root) }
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

    /// Whether the root adapter has said the program is over.
    private var rootTerminated = false
    private var pausedThread: Int?

    /// Connections whose events are still being passed on: the stream ends after the last of them, so a child's
    /// last output — debugpy's program runs in one — isn't lost when the root's connection ends first.
    private var forwarding = 0

    /// Passes on a session's events, until its adapter connection ends.
    private func forward(_ client: DAPClient) async {
        defer {
            forwarding -= 1
            if forwarding == 0 { sink.finish() }
        }
        let id = ObjectIdentifier(client)
        for await event in client.events {
            if event.name == "initialized" { markInitialized(id) }
            if id == ObjectIdentifier(root) {
                switch event.name {
                case "terminated": rootTerminated = true
                case "stopped": pausedThread = event.body["threadId"]?.intValue ?? 1
                case "continued", "exited": pausedThread = nil
                default: break
                }
            }
            if event.name == "output", let text = event.body["output"]?.stringValue { remember(text) }
            // A child's end — a worker thread, one of a runner's processes — isn't the program's: the requests go
            // back to the session before it, and the root says when everything has ended.
            if event.name == "terminated", let index = children.firstIndex(where: { ObjectIdentifier($0) == id }) {
                children.remove(at: index).close()
                if ObjectIdentifier(self.client) == id { self.client = children.last ?? root }
                continue
            }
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
        guard let reconnect, shutdown == nil else { return }
        do {
            // A child can have children of its own: a Node process's worker threads (Vitest runs its tests in them).
            let connection = try await reconnect()
            guard shutdown == nil else { connection.close(); return }
            let child = DAPClient(channel: connection) { [weak self] command, arguments in
                await self?.reverse(command, arguments)
            }
            children.append(child)
            forwarding += 1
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

    private func begin(breakpoints: [String: [SourceBreakpoint]], exceptions: [String]?) async throws {
        self.breakpoints = breakpoints
        self.exceptions = exceptions
        try await begin(root, request: configuration.request, arguments: DebugAdapters.requestArguments(configuration), breakpoints: breakpoints)
    }

    /// `initialize`, `launch` or `attach`, the breakpoints, `configurationDone` — on the root or a child.
    private func begin(_ client: DAPClient, request: String, arguments: JSONValue, breakpoints: [String: [SourceBreakpoint]]) async throws {
        let id = ObjectIdentifier(client)
        let capabilities = try await client.request("initialize", .object([
            "clientID": .string("ai-studio"), "clientName": .string("AI Studio"),
            "adapterID": .string(DebugAdapters.adapterID(configuration.type)),
            "pathFormat": .string("path"), "linesStartAt1": .bool(true), "columnsStartAt1": .bool(true),
            "supportsVariableType": .bool(true), "supportsRunInTerminalRequest": .bool(false), "supportsProgressReporting": .bool(true),
            "locale": .string("en"),
        ]), timeout: .seconds(120))
        if client === root { self.capabilities = capabilities }
        // Some adapters answer `launch` only after `configurationDone`, so it waits while the breakpoints go in.
        let launch = try await client.send(request, arguments)
        let launchResult = Task { [client] in try await client.response(to: launch) }
        Task {
            do { _ = try await launchResult.value } catch { self.failLaunch(id, error) }
        }
        try await waitForInitialized(id)
        for (path, list) in breakpoints where !list.isEmpty {
            _ = try? await setBreakpoints(path, list, on: client, capabilities: capabilities)
        }
        if capabilities["exceptionBreakpointFilters"] != nil {
            let filters = exceptions ?? Self.exceptionFilters(capabilities).filter(\.isDefault).map(\.filter)
            _ = try? await client.request("setExceptionBreakpoints", .object(["filters": .array(filters.map { .string($0) })]))
        }
        if capabilities["supportsConfigurationDoneRequest"] == .bool(true) {
            try await client.request("configurationDone")
        }
        _ = try await launchResult.value
    }

    private func waitForInitialized(_ id: ObjectIdentifier) async throws {
        guard shutdown == nil else { throw CancellationError() }
        if initializedClients.contains(id) { return }
        if let failure = launchFailures[id] { throw failure }
        // Delve builds the program first, and the first build in a fresh sandbox downloads every module: a large
        // service takes minutes. Stop ends a wait that is too long.
        let timeout = Task {
            try await Task.sleep(for: .seconds(900))
            self.failLaunch(id, DAPError(String(localized: "The debug adapter didn’t get ready in 15 minutes.")))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { initializing[id] = $0 }
    }

    // MARK: While it runs

    @discardableResult
    public func setBreakpoints(_ path: String, lines: [Int]) async throws -> [DebugBreakpoint] {
        try await setBreakpoints(path, lines.map { SourceBreakpoint(line: $0) })
    }

    @discardableResult
    public func setBreakpoints(_ path: String, _ list: [SourceBreakpoint]) async throws -> [DebugBreakpoint] {
        breakpoints[path] = list.isEmpty ? nil : list
        return try await setBreakpoints(path, list, on: client, capabilities: capabilities)
    }

    private func setBreakpoints(_ path: String, _ list: [SourceBreakpoint], on client: DAPClient, capabilities: JSONValue) async throws -> [DebugBreakpoint] {
        // Conditions, hit counts and log messages only where the adapter says it takes them.
        func supports(_ key: String) -> Bool { capabilities[key] == .bool(true) }
        let items: [JSONValue] = list.map { breakpoint in
            var item: [String: JSONValue] = ["line": .number(Double(breakpoint.line))]
            if let condition = breakpoint.condition, !condition.isEmpty, supports("supportsConditionalBreakpoints") { item["condition"] = .string(condition) }
            if let hits = breakpoint.hitCondition, !hits.isEmpty, supports("supportsHitConditionalBreakpoints") { item["hitCondition"] = .string(hits) }
            if let message = breakpoint.logMessage, !message.isEmpty, supports("supportsLogPoints") { item["logMessage"] = .string(message) }
            return .object(item)
        }
        let body = try await client.request("setBreakpoints", .object([
            "source": .object(["path": .string(sourceMap.remote(path)), "name": .string((path as NSString).lastPathComponent)]),
            "breakpoints": .array(items),
            "lines": .array(list.map { .number(Double($0.line)) }),
        ]))
        return (body["breakpoints"]?.arrayValue ?? []).enumerated().map { index, item in
            DebugBreakpoint(
                line: item["line"]?.intValue ?? (index < list.count ? list[index].line : 0),
                verified: item["verified"] == .bool(true), message: item["message"]?.stringValue
            )
        }
    }

    /// The exception breakpoints the adapter offers.
    public var exceptionFilters: [ExceptionFilter] { Self.exceptionFilters(capabilities) }

    static func exceptionFilters(_ capabilities: JSONValue) -> [ExceptionFilter] {
        (capabilities["exceptionBreakpointFilters"]?.arrayValue ?? []).compactMap { item in
            guard let filter = item["filter"]?.stringValue else { return nil }
            return ExceptionFilter(filter: filter, label: item["label"]?.stringValue ?? filter, description: item["description"]?.stringValue,
                                   isDefault: item["default"] == .bool(true))
        }
    }

    /// Which of the adapter's own features it has: conditions, hit counts, logpoints, changing values.
    public var supportsConditions: Bool { capabilities["supportsConditionalBreakpoints"] == .bool(true) }
    public var supportsHitConditions: Bool { capabilities["supportsHitConditionalBreakpoints"] == .bool(true) }
    public var supportsLogPoints: Bool { capabilities["supportsLogPoints"] == .bool(true) }
    public var supportsSetVariable: Bool { capabilities["supportsSetVariable"] == .bool(true) }

    /// Turns on these exception filters, by their `filter` names; the rest go off.
    public func setExceptionBreakpoints(_ filters: [String]) async throws {
        exceptions = filters
        _ = try await client.request("setExceptionBreakpoints", .object(["filters": .array(filters.map { .string($0) })]))
    }

    /// Sets a variable in a scope or structure (`container` is its reference); returns the value as the adapter shows it.
    public func setVariable(_ name: String, to value: String, in container: Int) async throws -> String {
        let body = try await client.request("setVariable", .object([
            "variablesReference": .number(Double(container)), "name": .string(name), "value": .string(value),
        ]))
        return body["value"]?.stringValue ?? value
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
                id: id, name: item["name"]?.stringValue ?? "", path: item["source"]?["path"]?.stringValue.map(sourceMap.local),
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
    public func evaluate(_ expression: String, frame: Int?, context: String = "repl") async throws -> String {
        var arguments: [String: JSONValue] = ["expression": .string(expression), "context": .string(context)]
        if let frame { arguments["frameId"] = .number(Double(frame)) }
        return try await client.request("evaluate", .object(arguments))["result"]?.stringValue ?? ""
    }

    public enum Step: String, Sendable {
        case `continue`, next, stepIn, stepOut, pause
    }

    public func step(_ step: Step, thread: Int) async throws {
        try await client.request(step.rawValue, .object(["threadId": .number(Double(thread))]))
    }

    private var shutdown: Task<Void, Never>?

    /// Stop, cancellation and natural termination may overlap. All callers wait for the same cleanup.
    public func stop() async {
        if let shutdown { await shutdown.value; return }
        let task = Task { await self.disconnect() }
        shutdown = task
        await task.value
    }

    /// A multi-client Delve server keeps its breakpoints and pause state after disconnect.
    /// Remove our source breakpoints before continuing or the next request can block again.
    private func releaseDelve() async {
        for (path, list) in breakpoints where !list.isEmpty {
            guard !Task.isCancelled else { return }
            _ = try? await setBreakpoints(path, [], on: root, capabilities: capabilities)
        }
        if let pausedThread, !Task.isCancelled {
            _ = try? await root.request("continue", .object(["threadId": .number(Double(pausedThread))]))
        }
    }

    /// A launched program is stopped, an attached one keeps running.
    private func disconnect() async {
        for id in Array(initializing.keys) { failLaunch(id, CancellationError()) }
        let terminate = configuration.request == "launch"
        if configuration.request == "attach", configuration.type == "go", configuration.arguments["mode"]?.stringValue == "remote",
           !rootTerminated, forwarding > 0 {
            try? await withTimeout(.seconds(3)) { await self.releaseDelve() }
        }
        _ = try? await withTimeout(.seconds(3)) { [root] in
            try await root.request("disconnect", .object(["terminateDebuggee": .bool(terminate), "restart": .bool(false)]))
        }
        // Flutter's adapter answers at once and then stops the app through `flutter run`, which closes the Chrome or
        // simulator app it started: closed before that, the adapter takes `flutter run` along and the app stays.
        // So the adapter is given a while to say the program is over, or to end.
        if terminate {
            let deadline = ContinuousClock.now + .seconds(15)
            while !rootTerminated, forwarding > 0, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        for child in children { child.close() }
        root.close()
        server?.stop()
        server = nil
        await languageServer?.stop()
        languageServer = nil
        bridge?.stop()
        bridge = nil
        background?.stop()
        background = nil
    }

    /// The program the session waits on beside its adapter's server, as a front end's dev server.
    private var background: RunningCommand?

    private func keep(background: RunningCommand?) {
        self.background = background
    }

    /// A language server the adapter lives in, as Java's: it goes when the session does.
    private var languageServer: LanguageServer?

    private func keep(_ server: LanguageServer?) {
        languageServer = server
    }

    /// The browser bridge of a Flutter web app on another host: it goes when the session does.
    private var bridge: BrowserBridge?

    private func keep(_ bridge: BrowserBridge?) {
        self.bridge = bridge
    }

    /// `work`, or a timeout after `limit` — without waiting for `work` to notice it was cancelled: a task group would,
    /// and js-debug answers Chrome's disconnect only once the browser has gone, half a minute later.
    private func withTimeout<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = ResumeOnce<T>()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            let task = Task { do { once.resume(.success(try await work())) } catch { once.resume(.failure(error)) } }
            Task {
                try? await Task.sleep(for: limit)
                once.resume(.failure(DAPError("Timed out.")))
                task.cancel()
            }
        }
    }
}

/// A continuation resumed by whichever comes first.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    func set(_ continuation: CheckedContinuation<T, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(_ result: Result<T, any Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
