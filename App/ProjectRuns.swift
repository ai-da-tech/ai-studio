import Environments
import Foundation
import Observation
import Running
import Secrets
import Store
import Terminals

/// What a project can run and what is running: the configurations found in its files, and a session per run
/// with its output. Kept with the project's workspace, so switching projects leaves servers running.
@MainActor
@Observable
final class ProjectRuns {
    private(set) var configurations: [RunConfiguration] = []
    private(set) var isLoading = false
    private(set) var sessions: [RunSession] = []
    var shownSessionID: RunSession.ID?
    var showsPanel = false
    /// What the bottom panel shows: runs, the debugger or terminals.
    enum PanelTab: Hashable { case run, debug, terminal }
    var panelTab = PanelTab.run
    /// The configuration the Run button runs, remembered per project.
    var chosenID: String? {
        didSet { UserDefaults.standard.set(chosenID, forKey: "ChosenRun.\(projectKey)") }
    }

    /// Shells on the project's host, in the panel's Terminal tab.
    let terminals = TerminalList()

    private let projectKey: String
    private var host: any ProjectHost = LocalHost()
    private var terminalHost: any ProjectHost = LocalHost()
    private var terminalFolder: String?

    init(projectID: UUID) {
        projectKey = projectID.uuidString
        chosenID = UserDefaults.standard.string(forKey: "ChosenRun.\(projectKey)")
    }

    var chosen: RunConfiguration? {
        configurations.first { $0.id == chosenID } ?? configurations.first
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
        isLoading = true
        configurations = await RunDiscovery.discover(on: host, folders: folders)
        isLoading = false
    }

    /// Runs a configuration in its own session; one already running is restarted there.
    func run(_ configuration: RunConfiguration) {
        chosenID = configuration.id
        let session = self.session(for: configuration) ?? {
            let new = RunSession(configuration: configuration)
            sessions.append(new)
            return new
        }()
        shownSessionID = session.id
        showsPanel = true
        panelTab = .run
        session.start(on: host)
    }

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

    /// Opens another shell on the project's host.
    func openTerminal() {
        let folder = terminalFolder
        guard let launch = HostTerminal.shell(on: terminalHost, in: folder) else { return }
        terminals.open(name: folder.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Terminal"), launch: launch)
    }

    func close(_ session: RunSession) {
        session.stop()
        sessions.removeAll { $0.id == session.id }
        if shownSessionID == session.id { shownSessionID = sessions.last?.id }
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
    private(set) var state = State.running
    private var command: RunningCommand?
    private var reading: Task<Void, Never>?
    private var stopping = false

    static let limit = 1_000_000

    init(configuration: RunConfiguration) {
        self.configuration = configuration
    }

    func start(on host: any ProjectHost) {
        command?.stop()
        reading?.cancel()
        clear()
        append("$ \(configuration.command)\n")
        state = .running
        stopping = false
        let command = host.start(configuration.script, in: configuration.folder)
        self.command = command
        reading = Task { [weak self] in
            for await event in command.events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .output(let text):
                    append(Self.plain(text))
                case .exited(let status):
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
        command?.stop()
    }

    func clear() {
        output = ""
        resets += 1
    }

    private func append(_ text: String) {
        output += text
        if output.utf8.count > Self.limit {
            output = String(output.suffix(Self.limit / 2))
            resets += 1
        }
    }

    /// Output as plain text: terminal colours and titles dropped, a bare carriage return as a new line.
    static func plain(_ text: String) -> String {
        guard text.contains("\u{1B}") || text.contains("\r") else { return text }
        var result = text.replacing(/\x1B\[[0-?]*[ -\/]*[@-~]/, with: "")
        result = result.replacing(/\x1B\][^\x07\x1B]*(\x07|\x1B\\)/, with: "")
        return result.replacingOccurrences(of: "\r", with: "\n")
    }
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
            runs.run(configuration)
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
