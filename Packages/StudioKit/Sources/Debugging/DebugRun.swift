import AgentKit
import Environments
import Foundation
import Observation
import Running

/// One debug session as the panel shows it: its state, threads, the stopped thread's stack, the selected
/// frame's variables and the console.
@MainActor
@Observable
public final class DebugRun: Identifiable {
    public typealias State = DebugStatus.State

    public let id = UUID()
    /// The status the program exited with, as the adapter told it.
    private var exitStatus: Int?
    public let configuration: DebugConfiguration?
    public let name: String
    public private(set) var state = State.starting
    public private(set) var console = DebugConsoleBuffer()
    @ObservationIgnored private var pendingConsole = DebugConsoleBuffer()
    @ObservationIgnored private var consoleFlush: Task<Void, Never>?
    public private(set) var threads: [DebugThread] = []
    public private(set) var stoppedThread: Int?
    public private(set) var frames: [DebugFrame] = []
    public private(set) var selectedFrame: DebugFrame?
    public private(set) var scopes: [VariableNode] = []
    /// The exception breakpoints the adapter offers, and those turned on.
    public private(set) var exceptionFilters: [ExceptionFilter] = []
    public private(set) var enabledExceptions: Set<String> = []
    public var exceptionsChanged: ([String]) -> Void = { _ in }
    /// Done once at the next stop or end, as putting back the breakpoints a Run to Line changed.
    public var afterNextStop: (() -> Void)?
    /// Whether values can be changed while paused.
    public private(set) var canSetValues = false
    /// The watched expressions, and their values at the selected frame.
    public var watches: [String] = [] {
        didSet { if watches != oldValue { Task { await refreshWatches() } } }
    }
    public private(set) var watchValues: [String: String] = [:]
    /// How many times the program has stopped, so an agent's step can wait for the next stop.
    public private(set) var stops = 0
    private var session: DebugSession?
    public private(set) var canReconnect = false
    public var reconnectOnLoss = false {
        didSet { if reconnectOnLoss { trackContainer() } }
    }
    @ObservationIgnored private var sandbox: SandboxHost?
    @ObservationIgnored private var portLookup: Task<SandboxDebugPort?, Never>?

    private func trackContainer() {
        guard let sandbox, let configuration, session != nil, portLookup == nil else { return }
        portLookup = Task { await SandboxDebugPort.find(configuration, on: sandbox) }
    }

    @ObservationIgnored private var requestedExceptions: [String]?
    @ObservationIgnored private var currentBreakpoints: [String: [SourceBreakpoint]] = [:]

    static func supportsReconnect(_ configuration: DebugConfiguration, on host: any ProjectHost) -> Bool {
        guard host is SandboxHost, configuration.request == "attach",
              ["go", "python", "debugpy"].contains(configuration.type),
              configuration.prepare == nil, configuration.background == nil,
              configuration.arguments["debugServer"] == nil,
              case .connect(let address, _) = try? DebugAdapters.start(for: configuration, onMac: false)
        else { return false }
        return ["127.0.0.1", "localhost", "::1"].contains(address)
    }
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// The Dart VM service of a Dart or Flutter program, which DevTools connects to.
    public private(set) var vmServiceURI: String?
    /// A Flutter app, started: it takes hot reload and hot restart.
    public private(set) var isFlutterApp = false
    /// What the adapter says it is busy with — building, launching, waiting for the browser — while it lasts.
    public private(set) var progress: String?
    /// Every event of the debugger shows in the console.
    public var verbose = false
    private var progressTitles: [String: String] = [:]
    /// Whether the program runs on this Mac, where DevTools can open in the browser.
    public private(set) var isLocal = true
    private var devTools: Process?
    /// Where the session's DevTools serve its pages.
    private var devToolsPort: Int?
    /// Called when the place shown — the selected frame — changes.
    public var changed: () -> Void = {}
    public var flutterAppStart: (String) -> Void = { _ in }

    public init(configuration: DebugConfiguration?, name: String) {
        self.configuration = configuration
        self.name = name
    }

    public var isLive: Bool {
        switch state {
        case .starting, .running, .stopped: true
        case .ended, .failed: false
        }
    }

    public var isStopped: Bool {
        if case .stopped = state { true } else { false }
    }

    public func fail(_ message: String) {
        state = .failed(message)
        append("\(message)\n")
    }

    public func start(on host: any ProjectHost, breakpoints: [String: [SourceBreakpoint]], exceptions: [String]?, after previous: Task<Void, Never>? = nil,
               moveToMac: (@MainActor () async throws -> DebugConfiguration?)? = nil,
               refresh: (@Sendable (String) async throws -> Void)? = nil) {
        guard var configuration else { return }
        append(String(localized: "Starting “\(configuration.name)”…") + "\n")
        currentBreakpoints = breakpoints
        starting = Task {
            await previous?.value
            defer { starting = nil }
            do {
                try Task.checkCancellation()
                var host = host
                let projectHost = host
                if let moveToMac {
                    append(String(localized: "Bringing the working copy to this Mac…") + "\n")
                    if let moved = try await moveToMac() {
                        configuration = moved
                        host = LocalHost()
                        if let refresh, let folder = moved.copied?.folder { refreshCopy = { try await refresh(folder) } }
                        append(String(localized: "Runs on this Mac from a copy of the working copy: \(moved.copied?.copy ?? "")") + "\n")
                    }
                }
                try Task.checkCancellation()
                isLocal = host is LocalHost
                // An app on a device of this Mac's: the localhost ports it names reach the project's host when the
                // project is elsewhere, and this Mac from an Android device.
                if host is LocalHost, configuration.request == "launch" {
                    let notes = await LocalhostBridge.prepare(texts: configuration.texts, device: configuration.arguments["deviceId"]?.stringValue,
                                                              projectHost: projectHost is LocalHost ? nil : projectHost)
                    for note in notes { append(note + "\n") }
                }
                try Task.checkCancellation()
                canReconnect = Self.supportsReconnect(configuration, on: host)
                if canReconnect { sandbox = host as? SandboxHost }
                try await monitor(configuration, on: host, exceptions: exceptions)
            } catch {
                if !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
    }

    private func monitor(_ configuration: DebugConfiguration, on host: any ProjectHost, exceptions: [String]?) async throws {
        requestedExceptions = exceptions
        var retries = 0
        while isLive && stopping == nil {
            if retries > 0 {
                guard reconnectOnLoss else { state = .ended; return }
                let message = String(localized: "Reconnecting to debugger…") + " (\(retries)/8)"
                progress = message
                append(message + "\n")
                try await Task.sleep(for: .seconds(min(retries, 4)))
                guard reconnectOnLoss else { state = .ended; return }
            }
            try Task.checkCancellation()
            let active: DebugSession
            let sent = currentBreakpoints
            let filters = requestedExceptions
            do {
                var target = configuration
                if retries > 0, let mapping = await portLookup?.value {
                    target = try await mapping.resolve(configuration, on: host)
                }
                try Task.checkCancellation()
                active = try await DebugSession.start(target, on: host, onMac: host is LocalHost,
                                                      sourceBreakpoints: sent, exceptions: filters)
            } catch {
                if retries == 0 || retries >= 8 || Task.isCancelled { throw error }
                retries += 1
                continue
            }
            guard !Task.isCancelled, stopping == nil, retries == 0 || reconnectOnLoss else {
                await active.stop()
                state = .ended
                return
            }
            session = active
            if reconnectOnLoss { trackContainer() }
            if retries > 0 { append(String(localized: "Debugger reconnected.") + "\n") }
            progress = nil
            for (path, list) in currentBreakpoints where sent[path] != list {
                _ = try? await active.setBreakpoints(path, list)
            }
            exceptionFilters = await active.exceptionFilters
            enabledExceptions = Set(requestedExceptions ?? exceptionFilters.filter(\.isDefault).map(\.filter))
            if requestedExceptions != filters, let requestedExceptions {
                try? await active.setExceptionBreakpoints(requestedExceptions)
            }
            canSetValues = await active.supportsSetVariable
            if state == .starting { state = .running }
            var batch = 0
            for await event in active.events {
                await handle(event)
                batch += 1
                if batch == 64 {
                    batch = 0
                    await Task.yield()
                }
            }
            flushConsole()
            devTools.map(ProcessTree.end)
            devTools = nil
            await active.stop()
            session = nil
            clearStop()
            // An explicit stop or DAP termination is final. Only recover a lost transport.
            guard canReconnect, reconnectOnLoss, isLive, stopping == nil, exitStatus == nil else {
                if isLive { state = .ended }
                return
            }
            if retries >= 8 {
                fail(String(localized: "Debugger connection lost. Restart to try again."))
                return
            }
            threads = []
            watchValues = [:]
            progressTitles.removeAll()
            canSetValues = false
            state = .starting
            retries += 1
        }
    }

    private func handle(_ event: DAPEvent) async {
        if verbose, event.name != "output" {
            append("· \(event.name)" + Self.brief(event.body) + "\n")
        }
        switch event.name {
        case "progressStart":
            let id = event.body["progressId"]?.stringValue ?? ""
            let title = event.body["title"]?.stringValue ?? ""
            progressTitles[id] = title
            let message = event.body["message"]?.stringValue
            progress = [title, message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            if let progress, !progress.isEmpty {
                // Flutter's titles end with their own dots ("Launching…").
                append(progress + (progress.hasSuffix("…") || progress.hasSuffix("...") ? "" : "…") + "\n")
            }
        case "progressUpdate":
            let id = event.body["progressId"]?.stringValue ?? ""
            if let message = event.body["message"]?.stringValue, !message.isEmpty {
                progress = [progressTitles[id], message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            }
        case "progressEnd":
            let id = event.body["progressId"]?.stringValue ?? ""
            if let message = event.body["message"]?.stringValue, !message.isEmpty { append(message + "\n") }
            progressTitles[id] = nil
            progress = nil
        case "output":
            let category = event.body["category"]?.stringValue
            if category != "telemetry", let text = event.body["output"]?.stringValue { append(text) }
        case "stopped":
            let thread = event.body["threadId"]?.intValue
            // Dart pauses an isolate as it exits; the program is over, so it goes on rather than waiting.
            if event.body["reason"]?.stringValue == "exit", let session {
                try? await session.step(.continue, thread: thread ?? 1)
                return
            }
            state = .stopped(reason: event.body["description"]?.stringValue ?? event.body["reason"]?.stringValue ?? "")
            afterNextStop?()
            afterNextStop = nil
            stops += 1
            await refresh(thread: thread)
        case "continued":
            state = .running
            clearStop()
        case "dart.debuggerUris":
            vmServiceURI = event.body["vmServiceUri"]?.stringValue
        case "flutter.appStart":
            if isLocal, let id = event.body["deviceId"]?.stringValue { flutterAppStart(id) }
        case "flutter.appStarted":
            isFlutterApp = true
        case "terminated", "exited":
            if event.name == "exited", let code = event.body["exitCode"]?.intValue {
                append(String(localized: "The program exited with status \(code).") + "\n")
                exitStatus = code
            }
            if event.name == "terminated" {
                // A program that ended with an error shows so in red, not as a plain end.
                if let code = exitStatus, code != 0 {
                    state = .failed(String(localized: "Exited with status \(code)"))
                } else {
                    state = .ended
                }
                isFlutterApp = false
                devTools.map(ProcessTree.end)
                devTools = nil
                clearStop()
                if let session { await session.stop() }
            }
        default:
            break
        }
    }

    private func clearStop() {
        stoppedThread = nil
        frames = []
        selectedFrame = nil
        scopes = []
        changed()
    }

    /// Loads the threads and the stopped thread's stack, and selects its top frame with source.
    private func refresh(thread: Int?) async {
        guard let session else { return }
        threads = (try? await session.threads()) ?? []
        let chosen = thread ?? threads.first?.id
        stoppedThread = chosen
        guard let chosen else { return }
        frames = (try? await session.stackTrace(thread: chosen)) ?? []
        await select(frames.first { $0.path != nil } ?? frames.first)
    }

    public func select(thread: Int) async {
        guard let session else { return }
        stoppedThread = thread
        frames = (try? await session.stackTrace(thread: thread)) ?? []
        await select(frames.first { $0.path != nil } ?? frames.first)
    }

    public func select(_ frame: DebugFrame?) async {
        selectedFrame = frame
        scopes = []
        changed()
        guard let session, let frame else { return }
        let found = (try? await session.scopes(frame: frame.id)) ?? []
        scopes = found.map { VariableNode(name: $0.name, value: "", type: nil, reference: $0.reference, session: session, expanded: !$0.expensive) }
        for scope in scopes where scope.isExpanded { await scope.load() }
        await refreshWatches()
    }

    public func step(_ step: DebugSession.Step) {
        Task {
            do { try await perform(step) } catch { append(error.localizedDescription + "\n") }
        }
    }

    /// Steps, continues or pauses. A moved-on program runs until the adapter says it stopped again;
    /// not every adapter says `continued`, so the stop is cleared here.
    public func perform(_ step: DebugSession.Step) async throws {
        guard let session else { throw HostFailure("The session hasn’t started.") }
        let thread = stoppedThread ?? threads.first?.id ?? 1
        let before = stops
        try await session.step(step, thread: thread)
        if step != .pause, isStopped, stops == before {
            state = .running
            clearStop()
        }
    }

    public func evaluate(_ expression: String) {
        guard let session, !expression.isEmpty else { return }
        append("> \(expression)\n")
        let frame = selectedFrame?.id
        Task {
            do { append(try await session.evaluate(expression, frame: frame) + "\n") } catch { append(error.localizedDescription + "\n") }
        }
    }

    /// Evaluates in the selected frame, or the top one, with the question and answer in the console.
    public func evaluateForAgent(_ expression: String) async throws -> String {
        guard let session else { throw HostFailure("The session hasn’t started.") }
        append("> \(expression)\n")
        do {
            let value = try await session.evaluate(expression, frame: selectedFrame?.id ?? frames.first?.id)
            append(value + "\n")
            return value
        } catch {
            append(error.localizedDescription + "\n")
            throw error
        }
    }

    public var agentStatus: DebugStatus {
        return DebugStatus(name: name, state: state, stops: stops)
    }

    /// The state, and while stopped the stack and the top frame's variables, read afresh from the adapter.
    public func agentSnapshot() async -> DebugSnapshot {
        flushConsole()
        let console = String(self.console.text.suffix(4_000))
        guard isStopped, let session, let thread = stoppedThread ?? threads.first?.id else {
            return DebugSnapshot(status: agentStatus, console: console)
        }
        let frames = (try? await session.stackTrace(thread: thread, levels: 30)) ?? []
        var scopes: [DebugScopeValues] = []
        if let top = frames.first(where: { $0.path != nil }) ?? frames.first {
            for scope in (try? await session.scopes(frame: top.id)) ?? [] where !scope.expensive {
                scopes.append(DebugScopeValues(name: scope.name, variables: (try? await session.variables(scope.reference)) ?? []))
            }
        }
        return DebugSnapshot(status: agentStatus, thread: thread, frames: frames, scopes: scopes, console: console)
    }

    public func setBreakpoints(_ path: String, _ list: [SourceBreakpoint]) {
        currentBreakpoints[path] = list
        guard let session else { return }
        Task { _ = try? await session.setBreakpoints(path, list) }
    }

    /// Turns an exception filter on or off, for this session and the next of its kind.
    public func setException(_ filter: String, on: Bool) {
        if on { enabledExceptions.insert(filter) } else { enabledExceptions.remove(filter) }
        let filters = exceptionFilters.map(\.filter).filter(enabledExceptions.contains)
        requestedExceptions = filters
        exceptionsChanged(filters)
        guard let session else { return }
        Task {
            do { try await session.setExceptionBreakpoints(filters) } catch { append(error.localizedDescription + "\n") }
        }
    }

    /// Changes a variable while paused; the scopes are read again, as other values may follow from it.
    public func setValue(_ node: VariableNode, to value: String) {
        guard let session, node.container > 0 else { return }
        Task {
            do {
                node.value = try await session.setVariable(node.name, to: value, in: node.container)
                await refreshWatches()
            } catch {
                append(error.localizedDescription + "\n")
            }
        }
    }

    /// Evaluates the watches at the selected frame; an error shows in place of the value.
    public func refreshWatches() async {
        guard let session, isStopped else {
            watchValues = [:]
            return
        }
        var values: [String: String] = [:]
        for expression in watches {
            do {
                values[expression] = try await session.evaluate(expression, frame: selectedFrame?.id, context: "watch")
            } catch {
                values[expression] = "⚠︎ " + error.localizedDescription
            }
        }
        watchValues = values
    }

    /// Brings the project's working copy to the copy on this Mac the session runs from; nil when it runs where
    /// the project is.
    private var refreshCopy: (@Sendable () async throws -> Void)?

    /// Flutter's hot reload: the changed code goes into the running app, which keeps its state.
    public func hotReload() {
        flutter("hotReload", String(localized: "Hot reload…"))
    }

    /// Flutter's hot restart: the app starts over with the changed code, losing its state.
    public func hotRestart() {
        flutter("hotRestart", String(localized: "Hot restart…"))
    }

    public enum FlutterUpdate: Equatable {
        case pending, succeeded, failed(String)
    }
    public private(set) var flutterUpdate: FlutterUpdate?
    public private(set) var flutterUpdateDuration: Duration?
    @ObservationIgnored private var updateID = UUID()

    private func flutter(_ command: String, _ note: String) {
        guard let session, isFlutterApp else { return }
        append(note + "\n")
        let refreshCopy = refreshCopy
        let request = UUID()
        updateID = request
        flutterUpdate = .pending
        flutterUpdateDuration = nil
        let started = ContinuousClock.now
        Task {
            do {
                try await refreshCopy?()
                try await session.custom(command)
                if updateID == request {
                    flutterUpdateDuration = started.duration(to: .now)
                    flutterUpdate = .succeeded
                }
            } catch {
                if updateID == request { flutterUpdate = .failed(error.localizedDescription) }
                append(error.localizedDescription + "\n")
            }
        }
    }

    /// One of DevTools' pages for the program, in the browser. `dart devtools` serves them, started once for the
    /// session without a browser of its own and kept until the session ends; each page opens on its address with
    /// the program's VM service.
    public func openDevTools(path: String, openURL: @escaping @MainActor (URL) -> Void) {
        guard let vmServiceURI, isLocal else { return }
        let open = { (port: Int) in
            var parts = URLComponents()
            parts.scheme = "http"
            parts.host = "127.0.0.1"
            parts.port = port
            parts.path = "/" + path
            parts.queryItems = [URLQueryItem(name: "uri", value: vmServiceURI)]
            if let url = parts.url { openURL(url) }
        }
        if let devToolsPort, devTools?.isRunning == true { open(devToolsPort); return }
        devTools.map(ProcessTree.end)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/zsh")
        // A login shell, so Flutter's dart is on the PATH as in Terminal.
        process.arguments = ["-lc", "exec dart devtools --machine --no-launch-browser --port=0"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            devTools = process
            append(String(localized: "Starting DevTools…") + "\n")
        } catch {
            append(error.localizedDescription + "\n")
            return
        }
        // It says where it serves in a line of JSON: {"event":"server.started","params":{"port":…}}.
        let handle = output.fileHandleForReading
        Task {
            guard let port = await Self.devToolsPort(from: handle) else {
                append(String(localized: "DevTools didn’t start.") + "\n")
                return
            }
            devToolsPort = port
            open(port)
        }
    }

    nonisolated private static func devToolsPort(from handle: FileHandle) async -> Int? {
        do {
            for try await line in handle.bytes.lines where line.contains("server.started") {
                guard let data = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                return (json["params"] as? [String: Any])?["port"] as? Int
            }
        } catch {}
        return nil
    }

    public func stop() {
        devTools.map(ProcessTree.end)
        devTools = nil
        guard stopping == nil else { return }
        guard let session else {
            if let starting {
                isStopping = true
                starting.cancel()
                stopping = Task {
                    await starting.value
                    isStopping = false
                }
            }
            if isLive { state = .ended }
            return
        }
        // It shows as stopping until the program has really gone: the adapter is given a while to end it, and
        // then it goes with everything it started.
        guard !isStopping else { return }
        isStopping = true
        append(String(localized: "Stopping…") + "\n")
        stopping = Task {
            await session.stop()
            isStopping = false
            if isLive { state = .ended }
            clearStop()
        }
    }

    /// Stop was pressed and the program hasn't ended yet.
    public private(set) var isStopping = false
    /// The stop under way, which a restart waits for: the old program holds its port until it has gone.
    public private(set) var stopping: Task<Void, Never>?

    /// An event's body in one short line, for the verbose console.
    private static func brief(_ body: JSONValue) -> String {
        guard body != .null, let data = try? JSONEncoder().encode(body), var text = String(data: data, encoding: .utf8), text != "{}" else { return "" }
        if text.count > 300 { text = String(text.prefix(300)) + "…" }
        return " " + text
    }

    private func append(_ text: String) {
        pendingConsole.append(text)
        guard consoleFlush == nil else { return }
        consoleFlush = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            self?.flushConsole()
        }
    }

    private func flushConsole() {
        consoleFlush?.cancel()
        consoleFlush = nil
        guard !pendingConsole.text.isEmpty else { return }
        console.append(ConsoleText.plain(pendingConsole.text), replacing: pendingConsole.resets > 0)
        pendingConsole = DebugConsoleBuffer()
    }
}

/// A variable, or a scope, whose children load when it is opened.
@MainActor
@Observable
public final class VariableNode: Identifiable {
    public let id = UUID()
    public let name: String
    public var value: String
    public let type: String?
    public let reference: Int
    /// The scope's or structure's reference it is in, which `setVariable` takes; 0 for a scope.
    public let container: Int
    public private(set) var children: [VariableNode]?
    public var isExpanded: Bool
    private let session: DebugSession

    public init(name: String, value: String, type: String?, reference: Int, session: DebugSession, expanded: Bool = false, container: Int = 0) {
        self.name = name
        self.value = value
        self.type = type
        self.reference = reference
        self.session = session
        self.isExpanded = expanded
        self.container = container
    }

    public var hasChildren: Bool { reference > 0 }

    public func load() async {
        guard hasChildren, children == nil else { return }
        let variables = (try? await session.variables(reference)) ?? []
        children = variables.map { VariableNode(name: $0.name, value: $0.value, type: $0.type, reference: $0.reference, session: session, container: reference) }
    }
}
