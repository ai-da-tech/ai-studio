import AgentKit
import CodeEditing
import Debugging
import Environments
import Foundation
import Observation

/// A project's debugging: the configurations of its `launch.json` files, its breakpoints (kept between
/// launches) and its debug sessions. Kept with the workspace, like runs.
@MainActor
@Observable
final class ProjectDebugger {
    private(set) var configurations: [DebugConfiguration] = []
    private(set) var compounds: [DebugCompound] = []
    private(set) var sessions: [DebugRun] = []
    var shownSessionID: DebugRun.ID?
    /// One-based lines by file path on the host.
    private(set) var breakpoints: [String: Set<Int>] = [:]
    var chosenName: String? {
        didSet { UserDefaults.standard.set(chosenName, forKey: "ChosenDebug.\(projectKey)") }
    }

    private let projectKey: String
    private var host: any ProjectHost = LocalHost()
    private var marks: [String: DebugMarks] = [:]
    /// Opens a file at a line, when the program stops somewhere.
    var reveal: (String, Int) -> Void = { _, _ in }

    init(projectID: UUID) {
        projectKey = projectID.uuidString
        chosenName = UserDefaults.standard.string(forKey: "ChosenDebug.\(projectKey)")
        if let saved = UserDefaults.standard.dictionary(forKey: "Breakpoints.\(projectKey)") as? [String: [Int]] {
            breakpoints = saved.mapValues(Set.init)
        }
    }

    var hasConfigurations: Bool { !configurations.isEmpty }

    /// The configuration or compound the Debug button starts.
    var chosen: String? {
        let names = compounds.map(\.name) + configurations.map(\.name)
        return names.contains(chosenName ?? "") ? chosenName : configurations.first?.name
    }

    var shownSession: DebugRun? {
        sessions.first { $0.id == shownSessionID } ?? sessions.last
    }

    var isActive: Bool { sessions.contains { $0.isLive } }

    /// Reads `.vscode/launch.json` in each repository.
    func reload(host: any ProjectHost, folders: [String]) async {
        self.host = host
        var configurations: [DebugConfiguration] = []
        var compounds: [DebugCompound] = []
        for folder in folders {
            guard let data = try? await host.read((folder as NSString).appendingPathComponent(".vscode/launch.json")) else { continue }
            let parsed = LaunchConfigurations.parse(String(decoding: data, as: UTF8.self), workspace: folder)
            configurations += parsed.configurations
            compounds += parsed.compounds
        }
        self.configurations = configurations
        self.compounds = compounds
    }

    // MARK: Breakpoints

    /// The marks an editor shows for a file; one object per file, kept current.
    func marks(for path: String) -> DebugMarks {
        if let existing = marks[path] { return existing }
        let new = DebugMarks()
        new.breakpoints = breakpoints[path] ?? []
        new.executionLine = executionLine(in: path)
        new.toggle = { [weak self] line in self?.toggleBreakpoint(path, line: line) }
        marks[path] = new
        return new
    }

    func toggleBreakpoint(_ path: String, line: Int) {
        var lines = breakpoints[path] ?? []
        if lines.contains(line) { lines.remove(line) } else { lines.insert(line) }
        breakpoints[path] = lines.isEmpty ? nil : lines
        marks[path]?.breakpoints = lines
        UserDefaults.standard.set(breakpoints.mapValues { Array($0).sorted() }, forKey: "Breakpoints.\(projectKey)")
        for run in sessions where run.isLive {
            run.setBreakpoints(host is LocalHost ? real(path) : path, lines: Array(lines).sorted())
        }
    }

    func clearBreakpoints() {
        for path in breakpoints.keys { marks[path]?.breakpoints = [] }
        let paths = Array(breakpoints.keys)
        breakpoints = [:]
        UserDefaults.standard.removeObject(forKey: "Breakpoints.\(projectKey)")
        for run in sessions where run.isLive {
            for path in paths { run.setBreakpoints(path, lines: []) }
        }
    }

    private func executionLine(in path: String) -> Int? {
        guard let frame = shownSession?.selectedFrame, let framePath = frame.path, same(framePath, path) else { return nil }
        return frame.line
    }

    /// Whether two paths name one file. On this Mac a folder may be reached through a symbolic link
    /// (/tmp is /private/tmp), and debuggers report the real path.
    private func same(_ a: String, _ b: String) -> Bool {
        a == b || (host is LocalHost && real(a) == real(b))
    }

    private func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Breakpoints as the debugger takes them: real paths on this Mac.
    private var breakpointsForDebugger: [String: [Int]] {
        Dictionary(breakpoints.map { (host is LocalHost ? real($0.key) : $0.key, Array($0.value).sorted()) }, uniquingKeysWith: { $0 + $1 })
    }

    /// Moves the arrow to the shown session's selected frame, and brings its file forward under the name the
    /// file tree knows it by.
    func locationChanged() {
        for (path, mark) in marks { mark.executionLine = executionLine(in: path) }
        if let frame = shownSession?.selectedFrame, let path = frame.path {
            let known = marks.keys.first { same($0, path) } ?? breakpoints.keys.first { same($0, path) }
            reveal(known ?? path, frame.line)
        }
    }

    // MARK: Sessions

    /// Starts the chosen configuration or compound; its pre-launch task runs first through `runs`.
    func start(_ name: String, runs: ProjectRuns) {
        chosenName = name
        if let compound = compounds.first(where: { $0.name == name }) {
            Task {
                guard await runFirst(compound.preLaunchTask, runs: runs) else { return }
                for member in compound.configurations {
                    if let configuration = configurations.first(where: { $0.name == member }) { begin(configuration) }
                }
            }
        } else if let configuration = configurations.first(where: { $0.name == name }) {
            Task {
                guard await runFirst(configuration.preLaunchTask, runs: runs) else { return }
                begin(configuration)
            }
        }
    }

    /// Runs a `tasks.json` task and waits for it; false when it fails or isn't there.
    private func runFirst(_ label: String?, runs: ProjectRuns) async -> Bool {
        guard let label else { return true }
        guard let task = runs.configurations.first(where: { $0.source == .vscode && $0.name == label }) else {
            let run = DebugRun(configuration: nil, name: label)
            run.fail(String(localized: "The task “\(label)” to run first isn’t in tasks.json."))
            sessions.append(run)
            shownSessionID = run.id
            return false
        }
        runs.run(task)
        guard let session = runs.session(for: task) else { return false }
        while session.state == .running { try? await Task.sleep(for: .milliseconds(200)) }
        return session.state == .exited(0)
    }

    /// Debugs a configuration made on the spot, such as for a test the editor marked.
    func debug(_ configuration: DebugConfiguration) {
        begin(configuration)
    }

    private func begin(_ configuration: DebugConfiguration) {
        // A configuration already being debugged starts over.
        if let old = sessions.first(where: { $0.configuration?.name == configuration.name }) {
            old.stop()
            sessions.removeAll { $0.id == old.id }
        }
        let run = DebugRun(configuration: configuration, name: configuration.name)
        run.changed = { [weak self] in self?.locationChanged() }
        sessions.append(run)
        shownSessionID = run.id
        run.start(on: host, breakpoints: breakpointsForDebugger)
    }

    func close(_ run: DebugRun) {
        run.stop()
        sessions.removeAll { $0.id == run.id }
        if shownSessionID == run.id { shownSessionID = sessions.last?.id }
        locationChanged()
    }

    func show(_ run: DebugRun) {
        shownSessionID = run.id
        locationChanged()
    }
}

/// One debug session as the panel shows it: its state, threads, the stopped thread's stack, the selected
/// frame's variables and the console.
@MainActor
@Observable
final class DebugRun: Identifiable {
    enum State: Equatable {
        case starting
        case running
        case stopped(reason: String)
        case ended
        case failed(String)
    }

    let id = UUID()
    let configuration: DebugConfiguration?
    let name: String
    private(set) var state = State.starting
    private(set) var console = ""
    private(set) var threads: [DebugThread] = []
    private(set) var stoppedThread: Int?
    private(set) var frames: [DebugFrame] = []
    private(set) var selectedFrame: DebugFrame?
    private(set) var scopes: [VariableNode] = []
    private var session: DebugSession?
    /// Called when the place shown — the selected frame — changes.
    var changed: () -> Void = {}

    init(configuration: DebugConfiguration?, name: String) {
        self.configuration = configuration
        self.name = name
    }

    var isLive: Bool {
        switch state {
        case .starting, .running, .stopped: true
        case .ended, .failed: false
        }
    }

    var isStopped: Bool {
        if case .stopped = state { true } else { false }
    }

    func fail(_ message: String) {
        state = .failed(message)
        append("\(message)\n")
    }

    func start(on host: any ProjectHost, breakpoints: [String: [Int]]) {
        guard let configuration else { return }
        append(String(localized: "Starting “\(configuration.name)”…") + "\n")
        Task {
            do {
                let session = try await DebugSession.start(configuration, on: host, onMac: host is LocalHost, breakpoints: breakpoints)
                self.session = session
                if state == .starting { state = .running }
                for await event in session.events { await handle(event) }
                if isLive { state = .ended }
                clearStop()
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func handle(_ event: DAPEvent) async {
        switch event.name {
        case "output":
            let category = event.body["category"]?.stringValue
            if category != "telemetry", let text = event.body["output"]?.stringValue { append(text) }
        case "stopped":
            let thread = event.body["threadId"]?.numberValue.map(Int.init)
            state = .stopped(reason: event.body["description"]?.stringValue ?? event.body["reason"]?.stringValue ?? "")
            await refresh(thread: thread)
        case "continued":
            state = .running
            clearStop()
        case "terminated", "exited":
            if event.name == "exited", let code = event.body["exitCode"]?.numberValue {
                append(String(localized: "The program exited with status \(Int(code)).") + "\n")
            }
            if event.name == "terminated" {
                state = .ended
                clearStop()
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

    func select(thread: Int) async {
        guard let session else { return }
        stoppedThread = thread
        frames = (try? await session.stackTrace(thread: thread)) ?? []
        await select(frames.first { $0.path != nil } ?? frames.first)
    }

    func select(_ frame: DebugFrame?) async {
        selectedFrame = frame
        scopes = []
        changed()
        guard let session, let frame else { return }
        let found = (try? await session.scopes(frame: frame.id)) ?? []
        scopes = found.map { VariableNode(name: $0.name, value: "", type: nil, reference: $0.reference, session: session, expanded: !$0.expensive) }
        for scope in scopes where scope.isExpanded { await scope.load() }
    }

    func step(_ step: DebugSession.Step) {
        guard let session else { return }
        let thread = stoppedThread ?? threads.first?.id ?? 1
        Task {
            do { try await session.step(step, thread: thread) } catch { append(error.localizedDescription + "\n") }
        }
    }

    func evaluate(_ expression: String) {
        guard let session, !expression.isEmpty else { return }
        append("> \(expression)\n")
        let frame = selectedFrame?.id
        Task {
            do { append(try await session.evaluate(expression, frame: frame) + "\n") } catch { append(error.localizedDescription + "\n") }
        }
    }

    func setBreakpoints(_ path: String, lines: [Int]) {
        guard let session else { return }
        Task { _ = try? await session.setBreakpoints(path, lines: lines) }
    }

    func stop() {
        guard let session else {
            if isLive { state = .ended }
            return
        }
        Task { await session.stop() }
        state = .ended
        clearStop()
    }

    private func append(_ text: String) {
        console += text
        if console.utf8.count > 500_000 { console = String(console.suffix(250_000)) }
    }
}

/// A variable, or a scope, whose children load when it is opened.
@MainActor
@Observable
final class VariableNode: Identifiable {
    let id = UUID()
    let name: String
    let value: String
    let type: String?
    let reference: Int
    private(set) var children: [VariableNode]?
    var isExpanded: Bool
    private let session: DebugSession

    init(name: String, value: String, type: String?, reference: Int, session: DebugSession, expanded: Bool = false) {
        self.name = name
        self.value = value
        self.type = type
        self.reference = reference
        self.session = session
        self.isExpanded = expanded
    }

    var hasChildren: Bool { reference > 0 }

    func load() async {
        guard hasChildren, children == nil else { return }
        let variables = (try? await session.variables(reference)) ?? []
        children = variables.map { VariableNode(name: $0.name, value: $0.value, type: $0.type, reference: $0.reference, session: session) }
    }
}
