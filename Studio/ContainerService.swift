import Containers
import Environments
import Foundation
import Observation
import OSLog

/// The Docker Engine on this Mac, without Docker Desktop: the engine given (Lima's), its state, starting and
/// stopping it, and the `docker` command in Terminal pointed at it.
@MainActor @Observable
final class ContainerService {
    static let shared = ContainerService(engine: LimaDockerEngine())
    /// The x86_64 machine QEMU emulates: slow, for amd64 programs to debug, as Rosetta can't stop them.
    static let intel = ContainerService(engine: LimaDockerEngine(machine: .intel), startup: .intel,
                                        standard: EngineResources(cpus: 4, memoryGiB: 4, diskGiB: 60))

    let resourcesKey: String
    let startup: EngineStartup
    private var quitting = false
    private var starting: Task<Void, Error>?
    let standardResources: EngineResources
    /// Whether it is the emulated x86_64 machine.
    var isIntel: Bool { (engine as? LimaDockerEngine)?.machine == .intel }
    /// The docker context AI Studio makes for its engine.
    static let contextName = "ai-studio"

    let engine: any ContainerEngine
    private(set) var state = EngineState.notInstalled
    /// What is being done, while it is.
    private(set) var activity: String?
    /// Lima's last lines while it works.
    private(set) var log: [String] = []
    private(set) var problem: String?
    /// The last start, stop or removal with every line it printed, for the page to show as it goes.
    private(set) var work: WorkLog?
    /// Whether `docker` in Terminal goes to this engine; nil until looked at or without the docker command.
    private(set) var usedInTerminal: Bool?

    init(engine: any ContainerEngine, startup: EngineStartup = .docker, standard: EngineResources = .standard) {
        self.engine = engine
        self.startup = startup
        resourcesKey = startup == .intel ? "DockerIntelEngineResources" : "DockerEngineResources"
        standardResources = standard
    }

    var resources: EngineResources {
        get {
            UserDefaults.standard.data(forKey: resourcesKey).flatMap { try? JSONDecoder().decode(EngineResources.self, from: $0) } ?? standardResources
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: resourcesKey) }
    }

    /// Install CLI components without changing the state of either VM.
    func prepare() async {
        await ToolUpdates.lima.installIfMissing()
        await ToolUpdates.compose.installIfMissing()
        await ToolUpdates.buildx.installIfMissing()
        await refresh()
    }

    func startAtLaunch() async {
        guard startup.automatic(in: .standard), !quitting else { return }
        await refresh()
        // Never install Homebrew packages or provision a new Intel VM in the background.
        if isIntel, state != .stopped || LimaDockerEngine.qemu == nil { return }
        guard state == .stopped || state == .notCreated else { return }
        await start(manual: false)
    }

    func refresh() async {
        guard activity == nil else { return }
        state = await engine.state()
        usedInTerminal = await DockerCommand.currentContext().map { $0 == Self.contextName }
    }

    func start(manual: Bool = true) async {
        guard startup.allowsStart(manual: manual, quitting: quitting) else { return }
        if state == .notInstalled { await ToolUpdates.lima.installIfMissing() }
        guard !quitting else { return }
        if isIntel, LimaDockerEngine.qemu == nil {
            guard manual else { return }
            await installQEMU()
            guard LimaDockerEngine.qemu != nil else { return }
        }
        if isIntel, let lima = engine as? LimaDockerEngine, !lima.isReady {
            guard manual else { return }
            await perform(String(localized: "Downloading Lima’s x86_64 guest agent…")) { try await lima.installGuestAgent() }
            guard lima.isReady else { return }
        }
        await perform(state == .notCreated ? String(localized: "Making the machine…") : String(localized: "Starting…")) {
            guard self.startup.allowsStart(manual: manual, quitting: self.quitting) else { return }
            let launch = Task {
                try Task.checkCancellation()
                try await self.engine.start(self.resources) { line in
                    Task { @MainActor in self.hear(line) }
                }
            }
            self.starting = launch
            defer { self.starting = nil }
            try await launch.value
        }
    }

    /// Only called by the approved start tool. Never change the user's terminal context.
    func startForAgent() async throws {
        guard activity == nil else { throw EngineError("AI Studio’s engine is busy. Check docker_engine_status again shortly.") }
        let current = await engine.state()
        try Task.checkCancellation()
        guard activity == nil else { throw EngineError("AI Studio’s engine is busy. Check docker_engine_status again shortly.") }
        state = current
        switch current {
        case .running: return
        case .failed(let reason): throw EngineError(reason)
        case .notInstalled: throw EngineError("Install AI Studio’s engine in Components, then retry docker_engine_start.")
        case .stopped, .notCreated:
            // This action has a one-time user approval, independent of automatic startup at launch.
            guard !quitting else { throw CancellationError() }
            if isIntel, LimaDockerEngine.qemu == nil || (engine as? LimaDockerEngine)?.isReady == false {
                throw EngineError("Finish setting up the Intel engine in Containers before starting it.")
            }
            await start(manual: true)
        }
        if let problem { throw EngineError(problem) }
    }

    func stop() async {
        await perform(String(localized: "Stopping…")) { try await self.engine.stop() }
    }

    func beginShutdown() {
        quitting = true
        starting?.cancel()
    }

    func stopForQuit() async {
        beginShutdown()
        _ = await starting?.result
        if !(await engine.stopForStudioQuit()) {
            Logger(subsystem: "tech.ai-da.studio", category: "Containers").error("Could not stop \(self.startup.rawValue, privacy: .public) at quit")
        }
    }

    /// QEMU from Homebrew, which the x86_64 machine needs; its lines shown as it installs.
    func installQEMU() async {
        guard let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            problem = String(localized: "The x86_64 machine needs QEMU, from Homebrew (brew.sh): brew install qemu")
            return
        }
        await perform(String(localized: "Installing QEMU from Homebrew…")) {
            let result = try await ProcessCommandRunner().run(URL(filePath: brew), ["install", "qemu"], environment: ["HOMEBREW_NO_AUTO_UPDATE": "1"]) { line in
                Task { @MainActor in self.hear(line) }
            }
            guard result.status == 0 else { throw EngineError(result.output.split(separator: "\n").suffix(3).joined(separator: "\n")) }
        }
    }

    func remove() async {
        await perform(String(localized: "Removing…")) { try await self.engine.remove() }
    }

    private func hear(_ line: String) {
        guard !line.isEmpty else { return }
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
        work?.hear(line + "\n")
    }

    private func perform(_ what: String, _ work: @escaping () async throws -> Void) async {
        guard activity == nil else { return }
        activity = what
        problem = nil
        log = []
        let shown = WorkLog(what == String(localized: "Starting…") ? String(localized: "Starting the Docker Engine") : what)
        self.work = shown
        do {
            try await work()
            shown.end(nil)
        } catch {
            problem = error.localizedDescription
            shown.end(problem)
        }
        activity = nil
        await refresh()
    }

    /// Points `docker` in Terminal at this engine — a context of its own, chosen — and gives it compose and
    /// buildx where it has none.
    func useInTerminal() async {
        problem = nil
        do {
            try await DockerCommand.use(context: Self.contextName, socket: engine.socket)
            DockerCommand.linkPlugins([ToolUpdates.compose.installed?.executable, ToolUpdates.buildx.installed?.executable].compactMap { $0 })
        } catch {
            problem = error.localizedDescription
        }
        await refresh()
    }
}

/// The `docker` command on this Mac — Homebrew's, or another on the usual paths — and its contexts and plugins.
enum DockerCommand {
    static let candidates = ["/opt/homebrew/bin/docker", "/usr/local/bin/docker"]

    static var executable: URL? {
        candidates.map { URL(filePath: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }

    static func run(_ arguments: [String]) async throws -> (status: Int32, output: String) {
        guard let executable else { throw EngineError(String(localized: "The docker command isn’t installed: brew install docker")) }
        return try await ProcessCommandRunner().run(executable, arguments, environment: [:], line: nil)
    }

    static func currentContext() async -> String? {
        guard let result = try? await run(["context", "show"]), result.status == 0 else { return nil }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func use(context: String, socket: URL) async throws {
        let host = "host=unix://" + socket.path(percentEncoded: false)
        let exists = (try? await run(["context", "inspect", context]))?.status == 0
        let made = try await run(["context", exists ? "update" : "create", context, "--description", "AI Studio's Docker Engine", "--docker", host])
        guard made.status == 0 else { throw EngineError(made.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let used = try await run(["context", "use", context])
        guard used.status == 0 else { throw EngineError(used.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// `~/.docker/cli-plugins/<name>` linked to AI Studio's copy where there is none, or where it points at
    /// nothing (Docker Desktop removed); a working one stays.
    static func linkPlugins(_ programs: [URL]) {
        let files = FileManager.default
        let folder = URL.homeDirectory.appending(path: ".docker/cli-plugins")
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        for program in programs {
            let link = folder.appending(path: program.lastPathComponent)
            let path = link.path(percentEncoded: false)
            if files.fileExists(atPath: path) { continue }
            try? files.removeItem(at: link)   // a link to nothing
            try? files.createSymbolicLink(at: link, withDestinationURL: program)
        }
    }
}
