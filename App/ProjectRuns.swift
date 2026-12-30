import Environments
import Foundation
import Observation
import Running
import Secrets
import Store
import Terminals
import Updates

/// What a project can run and what is running: the configurations found in its files, and a session per run
/// with its output. Kept with the project's workspace, so switching projects leaves servers running.
@MainActor
@Observable
final class ProjectRuns {
    private(set) var configurations: [RunConfiguration] = []
    private(set) var isLoading = false
    private(set) var sessions: [RunSession] = []
    var shownSessionID: RunSession.ID?
    var showsPanel = false {
        didSet { if !showsPanel { isMaximized = false } }
    }
    /// The panel filling the page, over the task and the files.
    var isMaximized = false
    /// What the bottom panel shows: runs, the debugger or terminals.
    typealias PanelTab = BottomPanelTab
    private var lastSessionTab: PanelTab?
    var panelTab = PanelTab.terminal {
        didSet { if panelTab != .terminal { lastSessionTab = panelTab } }
    }

    func togglePanel(debugger: ProjectDebugger) {
        guard !showsPanel else { showsPanel = false; return }
        let runID = PanelTab.active(selected: shownSessionID, live: sessions.filter { $0.state == .running }.map(\.id))
        let debugID = PanelTab.active(selected: debugger.shownSessionID, live: debugger.sessions.filter { $0.isLive && !$0.isStopping }.map(\.id))
        switch PanelTab.opening(previous: lastSessionTab, running: runID != nil, debugging: debugID != nil) {
        case .terminal:
            showTerminal()
        case .run:
            shownSessionID = runID
            panelTab = .run
            showsPanel = true
        case .debug:
            if let session = debugger.sessions.first(where: { $0.id == debugID }), debugger.shownSessionID != debugID {
                debugger.show(session)
            }
            panelTab = .debug
            showsPanel = true
        }
    }
    /// The configuration the Run button runs, remembered per project.
    var chosenID: String? {
        didSet { UserDefaults.standard.set(chosenID, forKey: "ChosenRun.\(projectKey)") }
    }

    /// Shells on the project's host, in the panel's Terminal tab.
    let terminals = TerminalList()

    private let projectKey: String
    private(set) var history = RunHistory() {
        didSet {
            if let data = try? JSONEncoder().encode(history) {
                UserDefaults.standard.set(data, forKey: "RunHistory." + projectKey)
            }
        }
    }
    private var host: any ProjectHost = LocalHost()
    private var terminalHost: any ProjectHost = LocalHost()
    private var terminalFolder: String?

    init(projectID: UUID) {
        projectKey = projectID.uuidString
        if let data = UserDefaults.standard.data(forKey: "RunHistory." + projectID.uuidString),
           var old = try? JSONDecoder().decode(RunHistory.self, from: data) {
            old.recover()
            history = old
        }
        chosenID = UserDefaults.standard.string(forKey: "ChosenRun.\(projectKey)")
    }

    /// The repository chosen in Git: the Run menu offers only its configurations; nil offers every one.
    var repository: String?

    /// What the Run menu offers: the chosen repository's configurations.
    var shownConfigurations: [RunConfiguration] {
        guard let repository else { return configurations }
        return configurations.filter { RepositoryScope.contains(repository, $0.folder) }
    }

    var chosen: RunConfiguration? {
        shownConfigurations.first { $0.id == chosenID } ?? shownConfigurations.first
    }

    var shownSession: RunSession? {
        sessions.first { $0.id == shownSessionID } ?? sessions.last
    }

    /// A configuration by the name the menu and agents use (with its folder), or by its own short name.
    func configuration(named name: String) -> RunConfiguration? {
        configurations.first { $0.title == name } ?? configurations.first { $0.name == name }
    }

    func session(for configuration: RunConfiguration) -> RunSession? {
        sessions.last { $0.configuration.id == configuration.id }
    }

    /// Looks for configurations again in the repositories' folders, as the host sees them.
    func reload(host: any ProjectHost, folders: [String]) async {
        self.host = host
        self.folders = folders
        isLoading = true
        configurations = await RunDiscovery.discover(on: host, folders: folders)
        let tasks = await tasksText(in: tasksFolder) ?? ""
        containerRuns = ContainerRun.all(in: tasks, launch: await launchText(in: tasksFolder))
        otherTasks = ContainerRun.taskList(tasks).compactMap { task in
            guard let label = task["label"] as? String, ["docker-run", "docker-compose"].contains(task["type"] as? String ?? "") else { return nil }
            return label
        }
        composeServices = await findComposeServices()
        isLoading = false
    }

    /// Labels of `tasks.json`'s container and compose tasks — what a container can start first.
    private(set) var otherTasks: [String] = []
    /// The services of the chosen repository's compose files, for a container to start first.
    private(set) var composeServices: [ComposeChoice] = []

    struct ComposeChoice: Hashable, Identifiable {
        /// The file as `tasks.json` names it, with `${workspaceFolder}`.
        let file: String
        let service: String
        var id: String { "\(file)|\(service)" }
        var label: String { "compose: \(service)" }
        var title: String { "\(service) · \(file.replacingOccurrences(of: "${workspaceFolder}/", with: ""))" }
    }

    private func findComposeServices() async -> [ComposeChoice] {
        guard let folder = tasksFolder else { return [] }
        var found: [ComposeChoice] = []
        var seen: Set<String> = []
        for configuration in configurations where configuration.source == .compose && RepositoryScope.contains(folder, configuration.folder) {
            guard let file = configuration.name.components(separatedBy: " · ").last else { continue }
            let relative = configuration.place.isEmpty ? file : "\(configuration.place)/\(file)"
            guard seen.insert(relative).inserted, let text = await read((folder as NSString).appendingPathComponent(relative)) else { continue }
            found += ComposeFile.services(in: text).map { ComposeChoice(file: "${workspaceFolder}/\(relative)", service: $0.name) }
        }
        return found
    }

    // MARK: Containers

    private(set) var folders: [String] = []
    /// The containers `tasks.json` of the chosen repository builds and runs, for editing.
    private(set) var containerRuns: [ContainerRun] = []
    /// The run being edited, with the label it had (nil for a new one).
    var editingContainer: (run: ContainerRun, label: String?)?

    /// The repository whose `.vscode/tasks.json` container runs are kept in: the one chosen in Git, else the main one.
    var tasksFolder: String? { repository ?? folders.first }
    var isLocal: Bool { host is LocalHost }

    func tasksText(in folder: String?) async -> String? {
        guard let folder else { return nil }
        return (try? await host.read((folder as NSString).appendingPathComponent(".vscode/tasks.json"))).map { String(decoding: $0, as: UTF8.self) }
    }

    func launchText(in folder: String?) async -> String? {
        guard let folder else { return nil }
        return await read((folder as NSString).appendingPathComponent(".vscode/launch.json"))
    }

    /// Called after a configuration is saved, so the Debug menu reads launch.json again.
    var afterSave: (@MainActor () async -> Void)?

    func read(_ path: String) async -> String? {
        (try? await host.read(path)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Writes the run into `tasks.json` (taking out the tasks it had under `old`) and looks for configurations again.
    func save(_ run: ContainerRun, replacing old: String?) async throws {
        guard let folder = tasksFolder else { throw ContainerRunError("The project has no folder to keep the configuration in.") }
        let services = composeServices.filter { run.dependsOn.contains($0.label) && !otherTasks.contains($0.label) }
            .map { (label: $0.label, file: $0.file, service: $0.service) }
        let text = try run.saved(into: await tasksText(in: folder), replacing: old, composeServices: services)
        try await host.write(Data(text.utf8), to: (folder as NSString).appendingPathComponent(".vscode/tasks.json"))
        // Its debug configuration in launch.json, or none there when it isn't debugged.
        let launch = await launchText(in: folder)
        let names = [old, run.label].compactMap(\.self).map { ContainerRun(label: $0).debugName }
        if run.debug != nil || launch.map({ text in names.contains { text.contains("\"\($0)\"") } }) == true {
            let saved = try LaunchFile.saved(run.debugConfiguration(), replacing: names, into: launch)
            try await host.write(Data(saved.utf8), to: (folder as NSString).appendingPathComponent(".vscode/launch.json"))
        }
        await reload(host: host, folders: folders)
        await afterSave?()
        chosenID = configurations.first { $0.source == .vscode && $0.name == run.label }?.id ?? chosenID
    }

    func remove(_ label: String) async throws {
        guard let folder = tasksFolder, let text = await tasksText(in: folder) else { return }
        try await host.write(Data(try ContainerRun.removed(label, from: text).utf8), to: (folder as NSString).appendingPathComponent(".vscode/tasks.json"))
        await reload(host: host, folders: folders)
    }

    /// For a project elsewhere: brings a repository's working copy there to its copy on this Mac (`ProjectDebugger.macCopy`).
    var macCopy: (@Sendable (String) async throws -> String)?

    /// Runs a configuration in its own session; one already running is restarted there.
    func run(_ configuration: RunConfiguration, reveal: Bool = true) {
        let session = self.session(for: configuration) ?? {
            let new = RunSession(configuration: configuration)
            sessions.append(new)
            return new
        }()
        session.finishHistory?(.stopped)
        let run = history.begin(configuration: configuration.id, title: configuration.title)
        session.finishHistory = { [weak self] result in self?.history.finish(run, result: result) }
        if reveal {
            chosenID = configuration.id
            shownSessionID = session.id
            showsPanel = true
            panelTab = .run
        }
        // A Flutter app of a project elsewhere on a device of this Mac's runs from a copy here.
        if let macCopy, configuration.goesToMacDevice,
           let repository = folders.first(where: { RepositoryScope.contains($0, configuration.folder) }) ?? folders.first {
            let host = self.host
            session.prepare(String(localized: "Bringing the working copy to this Mac…")) {
                let copy = try await macCopy(repository)
                try Task.checkCancellation()
                let moved = configuration.onMacCopy(copy, of: repository)
                let notes = await LocalhostBridge.prepare(texts: moved.texts, device: moved.device, projectHost: host)
                let preface = ([String(localized: "Runs on this Mac from a copy of the working copy: \(copy)")] + notes).map { $0 + "\n" }.joined()
                return { session.start(on: LocalHost(), preface: preface, configuration: moved) }
            }
            return
        }
        // Docker's plugins the run uses and docker lacks — compose, buildx — are installed first, on this Mac.
        let missing = host is LocalHost ? DockerPlugins.needed(by: configuration.script).filter { DockerPlugins.found($0) == nil } : []
        // A credential helper docker's config names and that is gone — Docker Desktop's, once it is removed —
        // fails every pull; the config is mended first.
        var notes: [String] = []
        if host is LocalHost, configuration.script.contains("docker ") {
            do {
                if let mended = try DockerCredentials.repair() {
                    notes.append(String(localized: "[~/.docker/config.json named a credential helper that isn’t installed: \(mended); the file as it was is config.json.before-ai-studio]"))
                }
            } catch {
                notes.append(String(localized: "[~/.docker/config.json couldn’t be mended: \(error.localizedDescription)]"))
            }
        }
        // Docker in a Docker Sandbox: the hosts the images' Dockerfiles fetch from are let through its policy first,
        // and the emulation of an image of another processor the project names is installed.
        let sandbox = ForeignPlatforms.usesDocker(configuration.script) ? (host as? SandboxHost)?.name : nil
        let builds = DockerfileHosts.builds(configuration.script)
        // An app on an Android device of this Mac's: the localhost ports it names are this Mac's there.
        let device = host is LocalHost ? configuration.device : nil
        guard !missing.isEmpty || sandbox != nil || device != nil else { session.start(on: host, preface: notes.map { $0 + "\n" }.joined()); return }
        let host = self.host
        let folders = self.folders
        session.prepare(!missing.isEmpty ? String(localized: "Installing \(missing.map(\.title).joined(separator: ", ")) for docker…")
                          : sandbox != nil ? String(localized: "Checking the hosts the images’ builds need…")
                          : String(localized: "Bringing the localhost ports to the device…")) { [notes] in
            var notes = notes
            if let device {
                notes += await LocalhostBridge.prepare(texts: configuration.texts, device: device, projectHost: nil)
            }
            try Task.checkCancellation()
            if let sandbox {
                let allowed = builds ? await DockerfileHosts.allowForBuild(in: sandbox, folders: folders) : []
                if !allowed.isEmpty {
                    notes.append(String(localized: "[Allowed in the sandbox for the images’ builds, as the project’s Dockerfiles fetch from them: \(allowed.joined(separator: ", "))]"))
                }
                try Task.checkCancellation()
                let missingDevices = await SandboxDevices.ensure(in: sandbox, folders: folders)
                if !missingDevices.isEmpty {
                    notes.append(String(localized: "[The sandbox couldn’t make \(missingDevices.joined(separator: ", ")), which the project’s compose files give their containers: those containers won’t start]"))
                }
                try Task.checkCancellation()
                let emulation = await ForeignPlatforms.prepare(in: sandbox, folders: folders)
                let platforms = emulation.platforms.joined(separator: ", ")
                if emulation.failed {
                    notes.append(String(localized: "[The project names images of another processor, and their emulation couldn’t be installed in the sandbox: they will fail with “exec format error”]"))
                } else if emulation.pagesTooLarge {
                    notes.append(String(localized: "[The sandbox runs the project’s \(platforms) images through QEMU, but its kernel’s \(emulation.pageSize / 1024) KB pages leave out programs with native libraries — numpy, TensorFlow and the like fail there with “failed to map segment”. Such an image runs with this Mac’s Docker engine, which has Rosetta, or on an SSH host.]"))
                } else if !emulation.platforms.isEmpty {
                    notes.append(String(localized: "[The sandbox runs the project’s \(platforms) images through QEMU’s emulation, slower than its own]"))
                }
            }
            for plugin in missing {
                try Task.checkCancellation()
                do {
                    if let done = try await DockerPlugins.ensure(plugin) { notes.append(String(localized: "[\(done) installed into ~/.docker/cli-plugins]")) }
                } catch {
                    notes.append(String(localized: "[\(plugin.title) couldn’t be installed: \(error.localizedDescription)]"))
                }
            }
            let preface = notes.map { $0 + "\n" }.joined()
            return { session.start(on: host, preface: preface) }
        }
    }

    /// Shows the Git tab.

    /// Shows the Terminal tab, with a shell open there.
    func showTerminal() {
        showsPanel = true
        panelTab = .terminal
        if terminals.sessions.isEmpty { openTerminal() }
    }

    /// Where the project's terminals open: in its sandbox, on its SSH host or on this Mac, in its first repository's
    /// folder as that host sees it. Known from the project itself, so a terminal opened before anything has loaded
    /// still goes to the right place.
    func terminalTarget(_ project: Project, vault: any SecretVault) {
        terminalHost = ProjectHosts.host(for: project, vault: vault)
        terminalFolder = ProjectHosts.folders(of: project).first
    }

    /// What a new terminal can be: a shell on the project's host first, then the other shells of this Mac — in the
    /// project's folder when it is on this Mac, in the home folder otherwise.
    var terminalProfiles: [TerminalProfile] {
        let folder = terminalFolder
        var profiles: [TerminalProfile] = []
        let isLocal = terminalHost is LocalHost
        switch terminalHost {
        case let remote as SSHHost:
            profiles.append(TerminalProfile(id: "ssh", title: "ssh · \(remote.host)", symbol: "network", launch: HostTerminal.ssh(remote, in: folder)))
        case let sandbox as SandboxHost:
            profiles.append(TerminalProfile(id: "sandbox", title: String(localized: "bash · Sandbox"), symbol: "checkerboard.shield",
                                            launch: HostTerminal.sandbox(sandbox.name, in: folder)))
        default:
            break
        }
        for shell in HostTerminal.localShells {
            let name = (shell as NSString).lastPathComponent
            profiles.append(TerminalProfile(id: shell, title: isLocal ? name : String(localized: "\(name) · This Mac"), symbol: "terminal",
                                            launch: HostTerminal.local(in: isLocal ? folder : nil, shell: shell)))
        }
        return profiles
    }

    /// Opens another shell on the project's host.
    func openTerminal() {
        guard let profile = terminalProfiles.first else { return }
        terminals.open(name: profile.title, launch: profile.launch)
    }

    func close(_ session: RunSession) {
        session.stop()
        session.finishHistory?(.stopped)
        sessions.removeAll { $0.id == session.id }
        if shownSessionID == session.id {
            shownSessionID = sessions.last { $0.state == .running }?.id ?? sessions.last?.id
        }
        if sessions.isEmpty { showsPanel = false }
    }

    var hasRunning: Bool { sessions.contains { $0.state == .running } }
}

/// One configuration's run: its output, kept to the last megabyte, and how it ended.
@MainActor
@Observable
final class RunSession: Identifiable {
    enum State: Equatable {
        case running
        case exited(Int32)
        case stopped
        case failed(String)
    }

    let id = UUID()
    let configuration: RunConfiguration
    private(set) var output = ""
    /// Counts the times the output was cleared or cut from the front, so a view showing it starts over.
    private(set) var resets = 0
    var finishHistory: ((RunHistory.Result) -> Void)?
    private(set) var state = State.running {
        didSet {
            switch state {
            case .running: return
            case .failed: finishHistory?(.failed)
            case .stopped: finishHistory?(.stopped)
            case .exited(let code): finishHistory?(.exited(code))
            }
            finishHistory = nil
        }
    }
    /// Its ports on localhost serve: the container's program is up, not only started.
    private(set) var ready = false
    private var watching: Task<Void, Never>?
    private var command: RunningCommand?
    private var reading: Task<Void, Never>?
    /// Preparation and the subsequent Colima wait can both be interrupted by Stop.
    private var starting: Task<Void, Never>?
    /// Tells this start from an earlier one whose wait is still ending.
    private var startToken = UUID()
    private var stopping = false

    static let limit = 1_000_000

    init(configuration: RunConfiguration) {
        self.configuration = configuration
    }

    /// Shows what happens before it starts, such as a plugin being installed.
    func prepare(_ note: String, work: @escaping @MainActor () async throws -> @MainActor () -> Void) {
        resetRun()
        append(note + "\n")
        starting = RunPreparation.start(work) { [weak self] result in
            self?.starting = nil
            switch result {
            case .success(let launch): launch()
            case .failure(let error): self?.fail(error.localizedDescription)
            }
        }
    }

    private func resetRun() {
        command?.stop()
        command = nil
        reading?.cancel()
        starting?.cancel()
        starting = nil
        startToken = UUID()
        clear()
        state = .running
        stopping = false
        ready = false
        watching?.cancel()
    }

    /// Says why it couldn't start.
    func fail(_ message: String) {
        append(message + "\n")
        state = .failed(message)
    }

    /// Starts it on `host`; `moved` is the configuration as it runs there when that differs, such as on a copy here.
    /// On this Mac, a command that uses docker waits first for the Colima profile whose engine it will talk to, if
    /// that isn't running: it is started, with its progress in the output, and the command runs once the engine answers.
    func start(on host: any ProjectHost, preface: String = "", configuration moved: RunConfiguration? = nil) {
        let configuration = moved ?? configuration
        resetRun()
        append(preface)
        append("$ \(configuration.command)\n")
        let engines = host is LocalHost ? DockerAutostart.targets(for: configuration.steps) : []
        guard !engines.isEmpty else { launch(on: host, configuration: configuration); return }
        let token = UUID()
        startToken = token
        starting = Task { [weak self] in
            guard let self else { return }
            let proceed = await bringUp(engines, token: token)
            guard proceed, !Task.isCancelled, startToken == token else { return }
            starting = nil
            launch(on: host, configuration: configuration)
        }
    }

    /// Waits for the Docker engines of these Colima profiles to answer, starting the profiles that are stopped.
    /// False when the run is not to go on: Colima didn't come up (the run has failed), or it was stopped meanwhile.
    private func bringUp(_ targets: [ColimaTarget], token: UUID) async -> Bool {
        enum Event: Sendable {
            case waiting
            case output(String)
        }
        for target in targets {
            let socket = (target.socketPath as NSString).abbreviatingWithTildeInPath
            let (events, sink) = AsyncStream.makeStream(of: Event.self)
            // What colima prints reaches the output in order, and not after the run was stopped or started again.
            let reader = Task {
                for await event in events where startToken == token {
                    switch event {
                    case .waiting: appendLine(String(localized: "Docker isn’t answering at \(socket): starting Colima, profile “\(target.profile)”…"))
                    case .output(let text): append(Self.plain(text))
                    }
                }
            }
            let outcome = await ColimaEngines.shared.ensure(target, output: { sink.yield(.output($0)) }, waiting: { sink.yield(.waiting) })
            sink.finish()
            await reader.value
            guard !Task.isCancelled, startToken == token else { return false }
            switch outcome {
            case .alreadyUp:
                break
            case .started:
                appendLine(String(localized: "[Colima is up: Docker answers at \(socket)]"))
            case .notInstalled:
                // Nothing to start it with: the command runs as before and docker says what it says.
                appendLine(String(localized: "[Docker isn’t answering at \(socket), and Colima isn’t installed, so it can’t be started (brew install colima)]"))
            case .failed(let why):
                appendLine("")
                fail(String(localized: "Colima couldn’t be started: \(why). The command was not run."))
                starting = nil
                return false
            case .timedOut:
                let minutes = Int(ColimaEngines.timeout.components.seconds / 60)
                appendLine("")
                fail(String(localized: "Colima didn’t bring Docker up at \(socket) within \(minutes) minutes. The command was not run."))
                starting = nil
                return false
            case .cancelled:
                return false
            }
        }
        return true
    }

    /// Runs the command: its output and its end come from here on.
    private func launch(on host: any ProjectHost, configuration: RunConfiguration) {
        let command = host.start(configuration.script, in: configuration.folder)
        self.command = command
        // Ports on this Mac only: a remote host's localhost isn't this one's.
        if host is LocalHost, !configuration.readyPorts.isEmpty { watching = Task { [weak self] in await self?.watch() } }
        reading = Task { [weak self] in
            for await event in command.events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .output(let text):
                    append(Self.plain(text))
                case .exited(let status):
                    watching?.cancel()
                    ready = false
                    state = stopping ? .stopped : .exited(status)
                    append(stopping ? "\n[stopped]\n" : "\n[exited with status \(status)]\n")
                case .failed(let message):
                    state = .failed(message)
                    append("\n\(message)\n")
                }
            }
        }
    }

    func stop() {
        guard state == .running else { return }
        stopping = true
        watching?.cancel()
        // Cancel preparation or the Colima wait before a command starts.
        if let starting {
            starting.cancel()
            self.starting = nil
            startToken = UUID()
            state = .stopped
            append("\n[stopped]\n")
            return
        }
        command?.stop()
    }

    /// Waits for every ready port to serve, while it runs.
    private func watch() async {
        let ports = configuration.readyPorts
        while state == .running, !Task.isCancelled {
            var all = true
            for port in ports where !(await PortProbe.serves(port)) { all = false; break }
            if all, state == .running {
                ready = true
                append("\n[ready · \(ports.map { "localhost:\($0)" }.joined(separator: ", "))]\n")
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func clear() {
        output = ""
        resets += 1
    }

    /// A line of its own: after a new line, with one at its end.
    private func appendLine(_ text: String) {
        if !output.isEmpty, !output.hasSuffix("\n") { append("\n") }
        if !text.isEmpty { append(text + "\n") }
    }

    private func append(_ text: String) {
        output += text
        if output.utf8.count > Self.limit {
            output = String(output.suffix(Self.limit / 2))
            resets += 1
        }
    }

    /// Output as plain text: terminal colours and titles dropped, a bare carriage return as a new line.
    static func plain(_ text: String) -> String { ConsoleText.plain(text) }
}

/// The run panel as agents' run tools see it.
struct AgentRunController: RunController {
    let runs: ProjectRuns

    func configurations() async -> [RunConfiguration] {
        await runs.configurations
    }

    func start(_ name: String) async throws {
        try await MainActor.run {
            guard let configuration = runs.configuration(named: name) else {
                throw HostFailure("There is no run configuration “\(name)”; list_run_configurations gives their names.")
            }
            runs.run(configuration, reveal: false)
        }
    }

    func status(_ name: String) async -> RunStatus? {
        await MainActor.run {
            guard let configuration = runs.configuration(named: name), let session = runs.session(for: configuration) else { return nil }
            let state: RunStatus.State = switch session.state {
            case .running: .running
            case .exited(let code): .exited(code)
            case .stopped: .stopped
            case .failed(let message): .failed(message)
            }
            return RunStatus(state: state, output: session.output)
        }
    }

    func stop(_ name: String) async {
        await MainActor.run {
            guard let configuration = runs.configuration(named: name) else { return }
            runs.session(for: configuration)?.stop()
        }
    }
}
