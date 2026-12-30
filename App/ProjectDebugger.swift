import AgentKit
import AppKit
import BuiltinTools
import CodeEditing
import Debugging
import Environments
import Foundation
import Observation
import Running
import SwiftUI

/// A project's debugging: the configurations of its `launch.json` files, its breakpoints (kept between
/// launches) and its debug sessions. Kept with the workspace, like runs.
@MainActor
@Observable
final class ProjectDebugger {
    /// launch.json's configurations.
    private(set) var launchConfigurations: [DebugConfiguration] = []
    /// The apps found without a launch.json (Flutter's `lib/main.dart`, Go's `main.go`…), as VS Code offers them.
    private(set) var detected: [DebugConfiguration] = []

    /// Everything the Debug menu offers: launch.json's first, then the detected ones it doesn't name.
    var configurations: [DebugConfiguration] {
        let named = Set(launchConfigurations.map(\.name))
        return launchConfigurations + detected.filter { !named.contains($0.name) }
    }
    private(set) var compounds: [DebugCompound] = []
    private(set) var sessions: [DebugRun] = []
    var shownSessionID: DebugRun.ID?
    /// One-based lines by file path on the host.
    private(set) var breakpoints: [String: Set<Int>] = [:]
    /// Conditions, hit counts and log messages, by file and line; a line without one stops every time.
    private(set) var details: [String: [Int: SourceBreakpoint]] = [:]
    /// Breakpoints kept but not passed to the debugger.
    private(set) var disabled: [String: Set<Int>] = [:]
    /// Expressions shown with their values at every stop.
    var watches: [String] {
        didSet {
            UserDefaults.standard.set(watches, forKey: "Watches.\(projectKey)")
            for run in sessions where run.isLive { run.watches = watches }
        }
    }
    var chosenName: String? {
        didSet { UserDefaults.standard.set(chosenName, forKey: "ChosenDebug.\(projectKey)") }
    }
    /// Sessions say more of what happens: Flutter runs with `--verbose`, and the debugger's events show in the
    /// console. Kept per project.
    var verbose: Bool {
        didSet { UserDefaults.standard.set(verbose, forKey: "VerboseDebug.\(projectKey)") }
    }

    private let projectKey: String
    private var host: any ProjectHost = LocalHost()
    /// The repositories' folders on the project's host.
    private var repositories: [String] = []
    /// For a project elsewhere — a sandbox, a container, an SSH host — brings a repository's working copy there to
    /// its copy on this Mac and gives the copy's path: what only the Mac runs is debugged there. Nil for a project
    /// on this Mac.
    var macCopy: (@Sendable (String) async throws -> String)?
    private var marks: [String: DebugMarks] = [:]
    /// Opens a file at a line, when the program stops somewhere.
    var reveal: (String, Int) -> Void = { _, _ in }

    init(projectID: UUID) {
        projectKey = projectID.uuidString
        chosenName = UserDefaults.standard.string(forKey: "ChosenDebug.\(projectKey)")
        verbose = UserDefaults.standard.bool(forKey: "VerboseDebug.\(projectKey)")
        if let saved = UserDefaults.standard.dictionary(forKey: "Breakpoints.\(projectKey)") as? [String: [Int]] {
            breakpoints = saved.mapValues(Set.init)
        }
        if let data = UserDefaults.standard.data(forKey: "BreakpointDetails.\(projectKey)"),
           let saved = try? JSONDecoder().decode([String: [SourceBreakpoint]].self, from: data) {
            details = saved.mapValues { Dictionary($0.map { ($0.line, $0) }, uniquingKeysWith: { $1 }) }
        }
        if let saved = UserDefaults.standard.dictionary(forKey: "DisabledBreakpoints.\(projectKey)") as? [String: [Int]] {
            disabled = saved.mapValues(Set.init)
        }
        watches = UserDefaults.standard.stringArray(forKey: "Watches.\(projectKey)") ?? []
    }

    /// The repository chosen in Git: the Debug menu offers only its configurations; nil offers every one.
    var repository: String?

    /// What the Debug menu offers of launch.json's configurations, the detected ones and the compounds: the
    /// chosen repository's.
    var shownLaunchConfigurations: [DebugConfiguration] { launchConfigurations.filter(isShown) }
    var shownConfigurations: [DebugConfiguration] { configurations.filter(isShown) }
    var shownCompounds: [DebugCompound] {
        let names = Set(shownConfigurations.map(\.name))
        return compounds.filter { $0.configurations.allSatisfy(names.contains) }
    }

    private func isShown(_ configuration: DebugConfiguration) -> Bool {
        guard let repository else { return true }
        return RepositoryScope.contains(repository, configuration.workspace)
    }

    var hasConfigurations: Bool { !shownConfigurations.isEmpty }

    /// The Flutter device chosen over the project's Dart files, for a Flutter app launched without one.
    var flutterDevice: () -> String? = { nil }
    var revealFlutterDevice: (String) -> Void = { _ in }

    /// The configuration or compound the Debug button starts.
    var chosen: String? {
        let names = shownCompounds.map(\.name) + shownConfigurations.map(\.name)
        return names.contains(chosenName ?? "") ? chosenName : shownConfigurations.first?.name
    }

    var shownSession: DebugRun? {
        sessions.first { $0.id == shownSessionID } ?? sessions.last
    }

    var isActive: Bool { sessions.contains { $0.isLive } }

    /// Reads `.vscode/launch.json` in each repository, and finds the apps of the projects `runs` has found.
    func reload(host: any ProjectHost, folders: [String], runs: [RunConfiguration]) async {
        self.host = host
        repositories = folders
        var configurations: [DebugConfiguration] = []
        var compounds: [DebugCompound] = []
        for folder in folders {
            guard let data = try? await host.read((folder as NSString).appendingPathComponent(".vscode/launch.json")) else { continue }
            let parsed = LaunchConfigurations.parse(String(decoding: data, as: UTF8.self), workspace: folder)
            configurations += parsed.configurations
            compounds += parsed.compounds
        }
        launchConfigurations = configurations
        self.compounds = compounds
        var found = await ProjectEntries.configurations(for: runs, on: host)
        // A native Android app — a Gradle wrapper and an app's manifest — debugs on a device of this Mac's.
        for folder in folders {
            let probe = try? await host.run("[ -f gradlew ] && ls */src/main/AndroidManifest.xml >/dev/null 2>&1", in: folder, timeout: .seconds(15))
            if probe?.status == 0 { found.append(DebugConfiguration.androidApp(folder: folder, device: nil)) }
        }
        detected = found
    }

    // MARK: Breakpoints

    /// The marks an editor shows for a file; one object per file, kept current.
    func marks(for path: String) -> DebugMarks {
        if let existing = marks[path] { return existing }
        let new = DebugMarks()
        new.breakpoints = breakpoints[path] ?? []
        new.kinds = kinds(in: path)
        new.executionLine = executionLine(in: path)
        new.toggle = { [weak self] line in self?.toggleBreakpoint(path, line: line) }
        new.breakpointMenu = { [weak self] line in self?.menu(for: path, line: line) }
        marks[path] = new
        return new
    }

    func toggleBreakpoint(_ path: String, line: Int) {
        var lines = breakpoints[path] ?? []
        if lines.contains(line) {
            lines.remove(line)
            // A breakpoint taken away takes its condition and its off switch with it.
            details[path]?[line] = nil
            disabled[path]?.remove(line)
        } else {
            lines.insert(line)
        }
        breakpoints[path] = lines.isEmpty ? nil : lines
        changedBreakpoints(in: path)
    }

    /// A breakpoint's condition, hit count or log message, made or changed; empty text takes it away.
    func edit(_ path: String, line: Int, condition: String? = nil, hitCondition: String? = nil, logMessage: String? = nil) {
        var breakpoint = details[path]?[line] ?? SourceBreakpoint(line: line)
        func clean(_ text: String?) -> String? { text.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } }
        if let condition { breakpoint.condition = clean(condition) }
        if let hitCondition { breakpoint.hitCondition = clean(hitCondition) }
        if let logMessage { breakpoint.logMessage = clean(logMessage) }
        let plain = breakpoint.condition == nil && breakpoint.hitCondition == nil && breakpoint.logMessage == nil
        details[path, default: [:]][line] = plain ? nil : breakpoint
        breakpoints[path, default: []].insert(line)
        changedBreakpoints(in: path)
    }

    func setEnabled(_ enabled: Bool, _ path: String, line: Int) {
        if enabled { disabled[path]?.remove(line) } else { disabled[path, default: []].insert(line) }
        changedBreakpoints(in: path)
    }

    func isEnabled(_ path: String, line: Int) -> Bool { !(disabled[path]?.contains(line) ?? false) }

    func detail(_ path: String, line: Int) -> SourceBreakpoint? { details[path]?[line] }

    /// The file's breakpoints as the debugger takes them: the ones turned on, with their conditions.
    private func sourceBreakpoints(in path: String) -> [SourceBreakpoint] {
        (breakpoints[path] ?? []).sorted().filter { isEnabled(path, line: $0) }.map { details[path]?[$0] ?? SourceBreakpoint(line: $0) }
    }

    private func kinds(in path: String) -> [Int: DebugMarks.Kind] {
        var kinds: [Int: DebugMarks.Kind] = [:]
        for line in breakpoints[path] ?? [] {
            if !isEnabled(path, line: line) { kinds[line] = .disabled }
            else if details[path]?[line]?.logMessage != nil { kinds[line] = .log }
            else if details[path]?[line] != nil { kinds[line] = .conditional }
        }
        return kinds
    }

    /// Saves the file's breakpoints, redraws its marks and passes them to the running sessions.
    private func changedBreakpoints(in path: String) {
        for key in Array(details.keys) where details[key]?.isEmpty ?? true { details[key] = nil }
        for key in Array(disabled.keys) where disabled[key]?.isEmpty ?? true { disabled[key] = nil }
        marks[path]?.breakpoints = breakpoints[path] ?? []
        marks[path]?.kinds = kinds(in: path)
        let defaults = UserDefaults.standard
        defaults.set(breakpoints.mapValues { Array($0).sorted() }, forKey: "Breakpoints.\(projectKey)")
        defaults.set(try? JSONEncoder().encode(details.mapValues { Array($0.values) }), forKey: "BreakpointDetails.\(projectKey)")
        defaults.set(disabled.mapValues { Array($0).sorted() }, forKey: "DisabledBreakpoints.\(projectKey)")
        for run in sessions where run.isLive {
            run.setBreakpoints(host is LocalHost ? real(path) : path, sourceBreakpoints(in: path))
        }
    }

    /// The menu of a breakpoint's dot: its condition, hit count and log message, off and on, away.
    private func menu(for path: String, line: Int) -> NSMenu? {
        let menu = NSMenu()
        if let run = shownSession, run.isStopped {
            menu.addItem(ClosureMenuItem(String(localized: "Run to Line \(line)")) { [weak self] in self?.runToLine(path, line: line) })
            menu.addItem(.separator())
        }
        guard breakpoints[path]?.contains(line) == true else {
            menu.addItem(ClosureMenuItem(String(localized: "Add Conditional Breakpoint…")) { [weak self] in
                if let text = TextPrompt.ask(String(localized: "Stop only when this is true"), detail: String(localized: "An expression in the program's language, such as count > 10."), value: ""), !text.isEmpty {
                    self?.edit(path, line: line, condition: text)
                }
            })
            menu.addItem(ClosureMenuItem(String(localized: "Add Logpoint…")) { [weak self] in
                if let text = TextPrompt.ask(String(localized: "Log instead of stopping"), detail: String(localized: "Printed to the debug console each time; {expression} is replaced by its value."), value: ""), !text.isEmpty {
                    self?.edit(path, line: line, logMessage: text)
                }
            })
            return menu
        }
        let current = details[path]?[line]
        menu.addItem(ClosureMenuItem(String(localized: "Condition…")) { [weak self] in
            if let text = TextPrompt.ask(String(localized: "Stop only when this is true"), detail: String(localized: "An expression in the program's language, such as count > 10."), value: current?.condition ?? "") {
                self?.edit(path, line: line, condition: text)
            }
        })
        menu.addItem(ClosureMenuItem(String(localized: "Hit Count…")) { [weak self] in
            if let text = TextPrompt.ask(String(localized: "Stop when hit this many times"), detail: String(localized: "As the debugger reads it: 5, or >= 5 for some."), value: current?.hitCondition ?? "") {
                self?.edit(path, line: line, hitCondition: text)
            }
        })
        menu.addItem(ClosureMenuItem(String(localized: "Log Message…")) { [weak self] in
            if let text = TextPrompt.ask(String(localized: "Log instead of stopping"), detail: String(localized: "Printed to the debug console each time; {expression} is replaced by its value."), value: current?.logMessage ?? "") {
                self?.edit(path, line: line, logMessage: text)
            }
        })
        menu.addItem(.separator())
        let enabled = isEnabled(path, line: line)
        menu.addItem(ClosureMenuItem(enabled ? String(localized: "Disable Breakpoint") : String(localized: "Enable Breakpoint")) { [weak self] in
            self?.setEnabled(!enabled, path, line: line)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Remove Breakpoint")) { [weak self] in self?.toggleBreakpoint(path, line: line) })
        return menu
    }

    /// Goes on until the shown session reaches the line: a breakpoint there for one stop, then the file's own
    /// breakpoints again.
    func runToLine(_ path: String, line: Int) {
        guard let run = shownSession, run.isStopped else { return }
        let target = host is LocalHost ? real(path) : path
        let own = sourceBreakpoints(in: path)
        run.setBreakpoints(target, own.filter { $0.line != line } + [SourceBreakpoint(line: line)])
        run.afterNextStop = { run.setBreakpoints(target, own) }
        run.step(.continue)
    }

    /// Starts the session's configuration again, from the beginning.
    func restart(_ run: DebugRun) {
        guard let configuration = run.configuration else { return }
        begin(configuration)
    }

    /// The exception filters chosen for an adapter type; nil leaves its defaults.
    func exceptions(for type: String) -> [String]? {
        UserDefaults.standard.stringArray(forKey: "Exceptions.\(projectKey).\(type)")
    }

    func setExceptions(_ filters: [String], for type: String) {
        UserDefaults.standard.set(filters, forKey: "Exceptions.\(projectKey).\(type)")
    }

    func clearBreakpoints() {
        for path in breakpoints.keys {
            marks[path]?.breakpoints = []
            marks[path]?.kinds = [:]
        }
        let paths = Array(breakpoints.keys)
        breakpoints = [:]
        details = [:]
        disabled = [:]
        for key in ["Breakpoints", "BreakpointDetails", "DisabledBreakpoints"] { UserDefaults.standard.removeObject(forKey: "\(key).\(projectKey)") }
        for run in sessions where run.isLive {
            for path in paths { run.setBreakpoints(host is LocalHost ? real(path) : path, []) }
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

    /// Breakpoints as the debugger takes them: real paths on this Mac, the ones turned on, with their conditions.
    private var breakpointsForDebugger: [String: [SourceBreakpoint]] {
        Dictionary(breakpoints.keys.map { (host is LocalHost ? real($0) : $0, sourceBreakpoints(in: $0)) }, uniquingKeysWith: { $0 + $1 })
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
        Task { _ = try? await launch(name, runs: runs) }
    }

    /// Starts a configuration or compound as `start` does and returns its session — a compound's first —
    /// once there is one, after the pre-launch task.
    @discardableResult
    func launch(_ name: String, runs: ProjectRuns, reveal: Bool = true) async throws -> DebugRun {
        if reveal { chosenName = name }
        let members: [DebugConfiguration]
        let first: String?
        if let compound = compounds.first(where: { $0.name == name }) {
            members = compound.configurations.compactMap { member in configurations.first { $0.name == member } }
            first = compound.preLaunchTask
        } else if let configuration = configurations.first(where: { $0.name == name }) {
            members = [configuration]
            first = configuration.preLaunchTask
        } else {
            throw HostFailure("There is no debug configuration “\(name)”; list_debug_configurations gives their names.")
        }
        guard await runFirst(first, runs: runs, reveal: reveal) else {
            if let failed = sessions.last, failed.name == first, !failed.isLive { return failed }
            throw HostFailure("The task “\(first ?? "")” to run first failed; read_run_output shows why.")
        }
        guard !members.isEmpty else { throw HostFailure("The compound “\(name)” names no configuration in launch.json.") }
        var started: [DebugRun] = []
        for member in members {
            let configuration = await onDevice(member)
            started.append(begin(verbose ? configuration.verbose() : configuration))
        }
        if reveal, first != nil, runs.showsPanel, runs.panelTab == .run,
           runs.shownSession?.configuration.name == first {
            runs.panelTab = .debug
        }
        return started[0]
    }

    /// Debugs a file's entry point as the editor's Debug item does: `function` names a test or benchmark,
    /// otherwise its `main`, otherwise its first.
    func launchEntry(file: String, function: String?) async throws -> DebugRun {
        if function == nil, let script = DebugConfiguration.script(file) { return begin(script) }
        let fileName = (file as NSString).lastPathComponent
        let text = String(decoding: try await host.read(file), as: UTF8.self)
        let entries = EntryPoints.find(fileName: fileName, text: text)
        let entry = if let function { entries.first { $0.name == function } } else { entries.first { $0.kind == .main } ?? entries.first }
        guard let entry else {
            throw HostFailure(function.map { "\(fileName) has no test or function “\($0)” to debug." } ?? "\(fileName) has no main or test to debug.")
        }
        guard var configuration = DebugConfiguration.entry(entry, folder: (file as NSString).deletingLastPathComponent, file: fileName) else {
            throw HostFailure("AI Studio can debug Go, Python, Rust, C, C++, Objective-C, Swift, Dart, Flutter, JavaScript and TypeScript files this way; for others, a launch.json configuration.")
        }
        // A Flutter app needs a device named, as the editor's Debug gives it.
        if entry.language == .dart, entry.kind == .main, host is LocalHost {
            configuration = configuration.on(flutterDevice: DebugConfiguration.defaultFlutterDevice(packageRoot: configuration.workspace))
        }
        return begin(configuration)
    }

    /// Debugs an Xcode scheme's app or a Swift package's executable on this Mac or a simulator, from the project's
    /// folder or `folder`.
    func launchXcode(folder: String?, scheme: String?, simulator: String?) throws -> DebugRun {
        guard let folder = folder ?? repositories.first else { throw HostFailure("The project has no folder to build.") }
        return begin(DebugConfiguration.xcodeApp(folder: folder, scheme: scheme, simulator: simulator))
    }

    /// Debugs a native Android app on a device or emulator of this Mac's, from the project's folder or `folder`.
    func launchAndroid(folder: String?, device: String?) throws -> DebugRun {
        guard let folder = folder ?? repositories.first else { throw HostFailure("The project has no folder to build.") }
        return begin(DebugConfiguration.androidApp(folder: folder, device: device))
    }

    // MARK: On this Mac

    /// Whether a configuration of a project elsewhere runs on this Mac: an Xcode app, a Flutter app on a device of
    /// the Mac's, a Swift package for the Mac alone (its tests and mains need the Mac's frameworks).
    func goesToMac(_ configuration: DebugConfiguration) async -> Bool {
        guard macCopy != nil else { return false }
        if configuration.onMac { return true }
        if configuration.type == "dart", let device = configuration.arguments["deviceId"]?.stringValue ?? flutterDevice(),
           FlutterMacDevice.id(device) != nil { return true }
        guard configuration.isSwift else { return false }
        // The package above the configuration's folder, up to its repository.
        var folder = configuration.workspace
        let top = repositories.first { RepositoryScope.contains($0, folder) } ?? "/"
        while true {
            if let manifest = try? await host.read((folder as NSString).appendingPathComponent("Package.swift")) {
                return SwiftPackages.isMacOnly(manifest: String(decoding: manifest, as: UTF8.self))
            }
            guard folder != top, folder != "/" else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    /// Whether an agent's target runs on this Mac though the project is elsewhere.
    func goesToMac(_ target: DebugTarget) async -> Bool {
        guard macCopy != nil else { return false }
        switch target {
        case .xcode, .android:
            return true
        case .configuration(let name):
            let names = compounds.first { $0.name == name }?.configurations ?? [name]
            for member in configurations where names.contains(member.name) {
                if await goesToMac(member) { return true }
            }
            return false
        case .entry(let file, let function):
            let fileName = (file as NSString).lastPathComponent
            guard let data = try? await host.read(file) else { return false }
            let entries = EntryPoints.find(fileName: fileName, text: String(decoding: data, as: UTF8.self))
            let entry = function.flatMap { name in entries.first { $0.name == name } } ?? entries.first { $0.kind == .main } ?? entries.first
            guard let entry, let configuration = DebugConfiguration.entry(entry, folder: (file as NSString).deletingLastPathComponent, file: fileName) else { return false }
            return await goesToMac(configuration)
        }
    }

    /// The configuration moved to the copy on this Mac of its repository, brought up to date first.
    func toMac(_ configuration: DebugConfiguration) async throws -> DebugConfiguration {
        guard let macCopy else { return configuration }
        guard let repository = repositories.first(where: { RepositoryScope.contains($0, configuration.workspace) }) ?? repositories.first else {
            throw HostFailure("The project has no repository to bring to this Mac.")
        }
        let copy = try await macCopy(repository)
        // The Flutter device the app goes to, named before the move takes the Mac's own id out of it.
        var moved = configuration
        if moved.type == "dart", moved.arguments["deviceId"] == nil, let device = flutterDevice() { moved = moved.on(flutterDevice: device) }
        return moved.onMacCopy(copy, of: repository)
    }

    /// A session by name, or the latest — live first.
    func session(named name: String?) -> DebugRun? {
        guard let name else { return sessions.last(where: \.isLive) ?? sessions.last }
        return sessions.last { $0.name == name }
    }

    func setBreakpoint(_ path: String, line: Int, enabled: Bool) {
        if (breakpoints[path]?.contains(line) ?? false) != enabled { toggleBreakpoint(path, line: line) }
    }

    /// Runs a `tasks.json` task and waits for it; false when it fails or isn't there.
    private func runFirst(_ label: String?, runs: ProjectRuns, reveal: Bool) async -> Bool {
        guard let label else { return true }
        guard let task = runs.configurations.first(where: { $0.source == .vscode && $0.name == label }) else {
            let run = DebugRun(configuration: nil, name: label)
            run.fail(String(localized: "The task “\(label)” to run first isn’t in tasks.json."))
            sessions.append(run)
            shownSessionID = run.id
            return false
        }
        runs.run(task, reveal: reveal)
        guard let session = runs.session(for: task) else { return false }
        while session.state == .running {
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return false }
        }
        return session.state == .exited(0)
    }

    /// Debugs a configuration made on the spot, such as for a test the editor marked.
    func debug(_ configuration: DebugConfiguration) {
        Task { begin(await onDevice(configuration)) }
    }

    /// A Flutter app's launch without a device goes to the one chosen over its files, or, on this Mac, to the
    /// desktop or Chrome as its Run does: Flutter's adapter won't pick one itself when several are connected.
    private func onDevice(_ configuration: DebugConfiguration) async -> DebugConfiguration {
        guard configuration.type == "dart", configuration.request == "launch", configuration.arguments["deviceId"] == nil,
              let pubspec = try? await host.read((configuration.folder as NSString).appendingPathComponent("pubspec.yaml")),
              String(decoding: pubspec, as: UTF8.self).range(of: #"(?m)^\s+sdk:\s*flutter"#, options: .regularExpression) != nil else { return configuration }
        var device = flutterDevice()
        // None chosen: a connected device the app is made for — the desktop, a booted simulator, the browser.
        if device == nil { device = await FlutterDevices.preferred(for: configuration.folder, on: host)?.id }
        if device == nil, host is LocalHost { device = DebugConfiguration.defaultFlutterDevice(packageRoot: configuration.folder) }
        return configuration.on(flutterDevice: device)
    }

    @discardableResult
    private func begin(_ configuration: DebugConfiguration) -> DebugRun {
        // A configuration already being debugged starts over.
        var previous: Task<Void, Never>?
        if let old = sessions.first(where: { $0.configuration?.name == configuration.name }) {
            old.stop()
            previous = old.stopping
            sessions.removeAll { $0.id == old.id }
        }
        let run = DebugRun(configuration: configuration, name: configuration.name)
        run.flutterAppStart = { [weak self, weak run] id in
            guard let self, let run, self.shownSessionID == run.id else { return }
            self.revealFlutterDevice(id)
        }
        run.verbose = verbose
        run.changed = { [weak self] in self?.locationChanged() }
        run.watches = watches
        run.exceptionsChanged = { [weak self] filters in self?.setExceptions(filters, for: configuration.type) }
        sessions.append(run)
        shownSessionID = run.id
        // A project elsewhere: what only the Mac runs goes to the copy here; a Flutter app there is brought again
        // before each hot reload, so the change saved in the project reaches it.
        var move: (@MainActor () async throws -> DebugConfiguration?)?
        var refresh: (@Sendable (String) async throws -> Void)?
        if let macCopy {
            move = { [weak self] () async throws -> DebugConfiguration? in
                guard let self else { return nil }
                guard await self.goesToMac(configuration) else { return nil }
                return try await self.toMac(configuration)
            }
            refresh = { repository in _ = try await macCopy(repository) }
        }
        run.start(on: host, breakpoints: breakpointsForDebugger, exceptions: exceptions(for: configuration.type), after: previous, moveToMac: move,
                  refresh: refresh)
        return run
    }

    func close(_ run: DebugRun) {
        run.stop()
        sessions.removeAll { $0.id == run.id }
        if shownSessionID == run.id {
            shownSessionID = sessions.last { $0.isLive && !$0.isStopping }?.id ?? sessions.last?.id
            selectConfiguration(of: shownSession)
        }
        locationChanged()
    }

    static let hotReloadOnSaveKey = "flutter.hotReloadOnSave"

    /// A Dart file saved: Flutter apps being debugged take a hot reload, unless turned off.
    func saved(_ url: URL) {
        guard url.pathExtension == "dart", UserDefaults.standard.object(forKey: Self.hotReloadOnSaveKey) as? Bool ?? true else { return }
        for run in sessions where run.isLive && run.isFlutterApp { run.hotReload() }
    }

    func show(_ run: DebugRun) {
        shownSessionID = run.id
        selectConfiguration(of: run)
        locationChanged()
    }

    private func selectConfiguration(of run: DebugRun?) {
        guard let name = run?.configuration?.name,
              shownConfigurations.contains(where: { $0.name == name }) else { return }
        chosenName = name
    }
}

extension DebugRun {
    /// DevTools' pages, as its tabs name them in the address.
    enum DevToolsPage: String, CaseIterable, Identifiable {
        case inspector, performance, cpuProfiler = "cpu-profiler", memory, network, logging, appSize = "app-size"
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .inspector: "Widget Inspector"
            case .performance: "Performance"
            case .cpuProfiler: "CPU Profiler"
            case .memory: "Memory"
            case .network: "Network"
            case .logging: "Logging"
            case .appSize: "App Size"
            }
        }
        var symbol: String {
            switch self {
            case .inspector: "square.stack.3d.up"
            case .performance: "speedometer"
            case .cpuProfiler: "cpu"
            case .memory: "memorychip"
            case .network: "network"
            case .logging: "text.alignleft"
            case .appSize: "chart.bar"
            }
        }
    }

    func openDevTools(_ page: DevToolsPage = .inspector) {
        openDevTools(path: page.rawValue, openURL: Self.openInChromium)
    }

    /// Chromium browsers DevTools works in, Chrome first: it is built for them, and Safari opens it broken.
    private static let chromiumBrowsers = [
        "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
        "org.chromium.Chromium", "ru.yandex.desktop.yandex-browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    /// The address in the first Chromium browser on this Mac, or in the default browser when there is none.
    private static func openInChromium(_ url: URL) {
        let workspace = NSWorkspace.shared
        guard let app = chromiumBrowsers.lazy.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first else {
            workspace.open(url)
            return
        }
        workspace.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// The debug panel as agents' debugging tools see it.
struct AgentDebugController: DebugController {
    let debugger: ProjectDebugger
    let runs: ProjectRuns

    @MainActor func configurations() async -> [String] {
        debugger.compounds.map(\.name) + debugger.configurations.map(\.name)
    }

    @MainActor func start(_ target: DebugTarget) async throws -> String {
        let run = switch target {
        case .configuration(let name): try await debugger.launch(name, runs: runs, reveal: false)
        case .entry(let file, let function): try await debugger.launchEntry(file: file, function: function)
        case .xcode(let folder, let scheme, let simulator): try debugger.launchXcode(folder: folder, scheme: scheme, simulator: simulator)
        case .android(let folder, let device): try debugger.launchAndroid(folder: folder, device: device)
        }
        return run.name
    }

    @MainActor func goesToMac(_ target: DebugTarget) async -> Bool {
        await debugger.goesToMac(target)
    }

    @MainActor func status(_ session: String?) async -> DebugStatus? {
        debugger.session(named: session)?.agentStatus
    }

    @MainActor func snapshot(_ session: String?) async -> DebugSnapshot? {
        guard let run = debugger.session(named: session) else { return nil }
        return await run.agentSnapshot()
    }

    @MainActor func breakpoints() async -> [String: [Int]] {
        debugger.breakpoints.mapValues { $0.sorted() }
    }

    @MainActor func setBreakpoint(_ path: String, line: Int, enabled: Bool) async {
        debugger.setBreakpoint(path, line: line, enabled: enabled)
    }

    @MainActor func setBreakpoint(_ path: String, line: Int, condition: String?, logMessage: String?) async {
        debugger.edit(path, line: line, condition: condition ?? "", logMessage: logMessage ?? "")
    }

    @MainActor func step(_ step: DebugSession.Step, session: String?) async throws {
        guard let run = debugger.session(named: session), run.isLive else { throw HostFailure("No debug session is running.") }
        try await run.perform(step)
    }

    @MainActor func evaluate(_ expression: String, session: String?) async throws -> String {
        guard let run = debugger.session(named: session), run.isLive else { throw HostFailure("No debug session is running.") }
        return try await run.evaluateForAgent(expression)
    }

    @MainActor func stop(_ session: String?) async {
        if let run = debugger.session(named: session) { debugger.close(run) }
    }
}

/// Whether a folder is a repository's own: the repository itself or inside it.
enum RepositoryScope {
    static func contains(_ repository: String, _ folder: String) -> Bool {
        let root = repository.hasSuffix("/") ? String(repository.dropLast()) : repository
        return folder == root || folder.hasPrefix(root + "/")
    }
}
