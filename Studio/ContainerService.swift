import Containers
import Foundation
import Observation

/// The Docker Engine on this Mac, without Docker Desktop: the engine given (Lima's), its state, starting and
/// stopping it, and the `docker` command in Terminal pointed at it.
@MainActor @Observable
final class ContainerService {
    static let shared = ContainerService(engine: LimaDockerEngine())

    static let resourcesKey = "DockerEngineResources"
    static let startsWithStudioKey = "DockerEngineStartsWithStudio"
    static let stopsOnQuitKey = "DockerEngineStopsOnQuit"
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

    init(engine: any ContainerEngine) {
        self.engine = engine
    }

    var resources: EngineResources {
        get {
            UserDefaults.standard.data(forKey: Self.resourcesKey).flatMap { try? JSONDecoder().decode(EngineResources.self, from: $0) } ?? .standard
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.resourcesKey) }
    }

    var startsWithStudio: Bool {
        get { UserDefaults.standard.bool(forKey: Self.startsWithStudioKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.startsWithStudioKey) }
    }

    /// At launch: what the engine needs comes from its releases if it isn't here yet, and the engine starts if
    /// the user asked for that.
    func prepare() async {
        await ToolUpdates.lima.installIfMissing()
        await ToolUpdates.compose.installIfMissing()
        await ToolUpdates.buildx.installIfMissing()
        await refresh()
        if startsWithStudio, state == .stopped || state == .notCreated { await start() }
    }

    func refresh() async {
        guard activity == nil else { return }
        state = await engine.state()
        usedInTerminal = await DockerCommand.currentContext().map { $0 == Self.contextName }
    }

    func start() async {
        if state == .notInstalled { await ToolUpdates.lima.installIfMissing() }
        await perform(state == .notCreated ? String(localized: "Making the machine…") : String(localized: "Starting…")) {
            try await self.engine.start(self.resources) { line in
                Task { @MainActor in self.hear(line) }
            }
        }
    }

    func stop() async {
        await perform(String(localized: "Stopping…")) { try await self.engine.stop() }
    }

    var stopsOnQuit: Bool {
        get { UserDefaults.standard.object(forKey: Self.stopsOnQuitKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.stopsOnQuitKey) }
    }

    /// Stops the engine as AI Studio quits, if it runs; a minute at most, so quitting doesn't hang on it.
    func stopForQuit() async {
        guard await engine.state() == .running else { return }
        let engine = engine
        let stopping = Task { try? await engine.stop() }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(60))
            stopping.cancel()
        }
        await stopping.value
        deadline.cancel()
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
