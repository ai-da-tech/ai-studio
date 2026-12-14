import AgentClients
import AgentKit
import Environments
import Foundation
import Observation
import Secrets

/// The external agents AI Studio knows — the ACP Registry's, or a built-in list when it can't be reached — and
/// those the user added, which projects can then put on tasks like `@dev`.
@MainActor
@Observable
final class ExternalAgents {
    static let shared = ExternalAgents()

    private(set) var catalog: [ExternalAgent] = AgentCatalog.builtIn
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// Registry ids of the agents the user added.
    private(set) var addedIDs: [String] {
        didSet { UserDefaults.standard.set(addedIDs, forKey: "ExternalAgents") }
    }

    private init() {
        // Claude's and Codex's adapters are part of @claude and @codex now, not agents of their own; Copilot is
        // gone (the user's call, 2026-12-15).
        addedIDs = (UserDefaults.standard.stringArray(forKey: "ExternalAgents") ?? [])
            .filter { !Self.adapterIDs.values.contains($0) && !Self.removed.contains($0) }
        if let data = try? Data(contentsOf: Self.cacheURL), let agents = try? AgentCatalog.parse(data), !agents.isEmpty {
            catalog = agents
        }
    }

    private static var cacheURL: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/acp-registry.json")
    }

    /// Fetches the registry; the last copy stays for when it can't be reached.
    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let (data, _) = try await URLSession.shared.data(from: AgentCatalog.registryURL)
            let agents = try AgentCatalog.parse(data)
            guard !agents.isEmpty else { return }
            catalog = agents
            loadError = nil
            try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.cacheURL, options: .atomic)
        } catch {
            loadError = error.localizedDescription
        }
    }

    var added: [ExternalAgent] {
        addedIDs.compactMap { id in catalog.first { $0.id == id } ?? AgentCatalog.builtIn.first { $0.id == id } }
    }

    func isAdded(_ agent: ExternalAgent) -> Bool { addedIDs.contains(agent.id) }

    func add(_ agent: ExternalAgent) {
        if !addedIDs.contains(agent.id) { addedIDs.append(agent.id) }
    }

    func remove(_ agent: ExternalAgent) {
        addedIDs.removeAll { $0 == agent.id }
    }

    /// The registry's adapters of the command-line agents: @claude and @codex run through them outside a Docker
    /// Sandbox, so the catalog doesn't offer them again.
    static let adapterIDs: [CLIAgent: String] = [.claude: "claude-acp", .codex: "codex-acp",
                                                 .opencode: "opencode", .kiro: "kiro", .cursor: "cursor"]

    /// The ACP adapter a command-line agent runs through on this Mac, an SSH host or an Apple container.
    func adapter(for agent: CLIAgent) -> ExternalAgent? {
        // Codex speaks its own app-server instead (`startCodex`).
        if agent == .codex { return AgentCatalog.codex }
        guard let id = Self.adapterIDs[agent] else { return nil }
        return catalog.first { $0.id == id } ?? AgentCatalog.builtIn.first { $0.id == id }
    }

    /// The registry's agents offered, in this order: the well-known coding agents, not the dozens of others. One
    /// added before stays.
    static let removed = ["github-copilot-cli"]
    static let popular = ["kilo", "gemini", "qwen-code", "goose", "cline", "amp-acp", "auggie", "factory-droid",
                          "junie", "mistral-vibe", "kimi-code"]

    /// The registry's agents to add: the popular ones, but not the adapters the command-line agents already are.
    var addable: [ExternalAgent] {
        catalog.filter { !Self.adapterIDs.values.contains($0.id) && (Self.popular.contains($0.id) || addedIDs.contains($0.id)) }
    }

    /// A project's agent id as it is now: `claude-acp` and `codex-acp` became `@claude` and `@codex`.
    static func current(_ id: String) -> String {
        Self.adapterIDs.first { $0.value == id }?.key.rawValue ?? id
    }

    /// The handle a project uses: `@gemini`, `@qwen`… (`@claude` and `@codex` are the command-line agents).
    static func handle(_ agent: ExternalAgent) -> String {
        switch agent.id {
        case "qwen-code": "qwen"
        default: agent.id
        }
    }

    /// Profiles for the command-line agents and the added ACP ones; `model` marks which they are.
    var profiles: [AgentProfile] {
        CLIAgent.allCases.map { AgentProfile(id: $0.rawValue, displayName: $0.name, systemPrompt: "", model: "cli:\($0.rawValue)") }
            + added.filter { !Self.adapterIDs.values.contains($0.id) }.map { agent in
                AgentProfile(id: Self.handle(agent), displayName: agent.name, systemPrompt: "", model: "acp:\(agent.id)")
            }
    }

    /// The command-line agent a profile stands for, if it is one.
    func cliAgent(for profile: AgentProfile) -> CLIAgent? {
        profile.model.hasPrefix("cli:") ? CLIAgent(rawValue: String(profile.model.dropFirst(4))) : nil
    }

    /// The external agent a profile stands for, if it is one.
    func agent(for profile: AgentProfile) -> ExternalAgent? {
        guard profile.model.hasPrefix("acp:") else { return nil }
        let id = String(profile.model.dropFirst(4))
        return catalog.first { $0.id == id } ?? AgentCatalog.builtIn.first { $0.id == id }
    }

    // MARK: API keys

    static func keyAccount(_ agent: ExternalAgent) -> String { "agent-key:\(agent.id)" }

    func apiKey(for agent: ExternalAgent) -> String? {
        (try? KeychainVault().read(Self.keyAccount(agent))) ?? nil
    }

    func setAPIKey(_ key: String, for agent: ExternalAgent) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { try? KeychainVault().delete(Self.keyAccount(agent)) } else { try? KeychainVault().save(trimmed, as: Self.keyAccount(agent)) }
    }

    // MARK: Starting

    /// Installs the agent on the host if it isn't there and starts it in `folder`, connected.
    func start(
        _ agent: ExternalAgent, on host: any ProjectHost, in folder: String, progress: (String) -> Void = { _ in },
        permission: @escaping @Sendable (AgentPermissionRequest) async -> String?
    ) async throws -> ExternalAgentSession {
        let uname = try await host.run("uname -sm", in: folder, timeout: .seconds(30)).output
        guard let platform = AgentCatalog.platform(uname: uname) else {
            throw HostFailure(String(localized: "\(agent.name) can’t run on this host (\(uname.trimmingCharacters(in: .whitespacesAndNewlines)))."))
        }
        let installed = try await host.run(agent.checkScript(platform: platform), in: folder, timeout: .seconds(30)).output
        if installed.contains("unsupported") {
            throw HostFailure(String(localized: "\(agent.name) has no build for \(platform)."))
        }
        var agent = agent
        if !installed.contains("yes") || isNPX(agent, on: platform) {
            guard let script = agent.installScript(platform: platform, bringingNode: host is SandboxHost || host is ContainerHost) else { throw HostFailure(String(localized: "\(agent.name) has no build for \(platform).")) }
            // A new version while an earlier one is unpacked: the earlier one starts now, the new one downloads for next time.
            if let listing = agent.installedVersionsScript(platform: platform),
               let earlier = agent.newestEarlier(of: (try? await host.run(listing, in: folder, timeout: .seconds(30)))?.output.split(separator: "\n").map(String.init) ?? []) {
                progress(String(localized: "\(agent.name) \(agent.version) is downloading for next time; starting \(earlier)…"))
                download(agent, script: script, on: host, in: folder)
                agent = agent.at(version: earlier)
            } else {
                progress(String(localized: "Downloading \(agent.name) \(agent.version) — the first time takes a few minutes…"))
                let result = try await install(agent, script: script, on: host, in: folder, progress: progress)
                guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        }
        guard var command = agent.command(platform: platform) else { throw HostFailure(String(localized: "\(agent.name) has no build for \(platform).")) }
        // Claude 5 thinks with its thinking sent empty unless a summary is asked for; the adapter asks when told so.
        // And it sums its conversation up where Providers says, for every step reads all of it again.
        if agent.id == "claude-acp" {
            // Its subagents' reading jobs on the cheaper model, as with `claude -p` (ClaudeCodeSession.environment).
            let extra = ClaudeCodeSession.environment(token: nil, subagentModel: ProviderSettings.subagentModel(for: .claudeSubscription),
                                                      compactWindow: ProviderSettings.compactWindow)
                .map { " \($0.key)=\($0.value)" }.joined()
            command = "env CLAUDE_CODE_THINKING_DISPLAY=summarized\(extra) " + command
        }
        // In a Docker Sandbox the key stays on the Mac with sbx: the agent holds a placeholder, which the sandbox's
        // proxy replaces in its requests to its API.
        if host is SandboxHost, let variable = agent.apiKeyVariable, let apiHost = agent.apiHost, let key = apiKey(for: agent) {
            try await DockerSandboxes.setPlaceholderSecret(key, host: apiHost, variable: variable, placeholder: agent.keyPlaceholder)
            command = "env \(variable)=\(agent.keyPlaceholder) " + command
        }
        // In an Apple container the key stays on the Mac with AI Studio's gateway: the agent holds a placeholder and
        // sends its requests to the gateway, which puts the key in and passes them on to its API.
        if let container = host as? ContainerHost, let variable = agent.apiKeyVariable, let route = agent.gatewayRoute, let key = apiKey(for: agent) {
            let port = try await ContainerNetworking.prepareGateway()
            guard let address = await ContainerNetworking.gateway(of: container.name) else {
                throw HostFailure(String(localized: "Can’t find how the container reaches this Mac."))
            }
            ContainerGateway.shared.setKey(key, placeholder: agent.keyPlaceholder)
            command = "env \(variable)=\(agent.keyPlaceholder) \(route.variable)=http://\(address):\(port)/\(route.path) " + command
        }
        var launch = host.launch(command, in: folder)
        // An API key reaches the agent through its environment, on this Mac only: over SSH it would travel in a
        // command line. In a sandbox or container it is a placeholder above; elsewhere the agent logs in its own way.
        if host is LocalHost, let variable = agent.apiKeyVariable, let key = apiKey(for: agent) {
            launch = ProcessLaunch(executable: launch.executable, arguments: launch.arguments, environment: launch.environment.merging([variable: key]) { _, new in new }, directory: launch.directory)
        }
        progress(String(localized: "Starting \(agent.name)…"))
        let session = try ExternalAgentSession(name: agent.name, launch: launch, host: host, folder: folder, permission: permission)
        try await session.connect()
        return session
    }

    /// Agents being downloaded in the background, by agent, version and host, so each downloads once.
    private static var downloading: Set<String> = []

    /// Runs an install script, telling every two seconds how much of the agent's download has come so far: a package
    /// of a hundred and more megabytes looked stuck at "Installing…" (the user, 2026-12-14).
    private func install(_ agent: ExternalAgent, script: String, on host: any ProjectHost, in folder: String,
                         progress: (String) -> Void) async throws -> CommandOutput {
        let state = InstallState()
        let running = Task {
            defer { state.isDone = true }
            return try await host.run(script, in: folder, timeout: .seconds(900))
        }
        let sizeScript = "du -sk \"\(agent.installFolder).partial-\"*/download 2>/dev/null | awk '{s+=$1} END {print s+0}'"
        while !state.isDone {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { running.cancel() }
            guard !state.isDone, let output = try? await host.run(sizeScript, in: folder, timeout: .seconds(10)).output,
                  let kilobytes = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)), kilobytes > 0, !state.isDone else { continue }
            let megabytes = kilobytes / 1024
            progress(String(localized: "Downloading \(agent.name): \(megabytes) MB…"))
        }
        return try await running.value
    }

    @MainActor private final class InstallState { var isDone = false }

    private func download(_ agent: ExternalAgent, script: String, on host: any ProjectHost, in folder: String) {
        let key = "\(agent.id)/\(agent.version)@\(String(describing: host))"
        guard !Self.downloading.contains(key) else { return }
        Self.downloading.insert(key)
        Task {
            _ = try? await host.run(script, in: folder, timeout: .seconds(1800))
            Self.downloading.remove(key)
        }
    }

    // MARK: Codex

    /// Codex where the project runs, through its own app-server: the host's `codex` if it has one, otherwise OpenAI's
    /// build of it, installed once and checked against its SHA-256. No Node either way.
    func startCodex(
        on host: any ProjectHost, in folder: String, tools: StudioToolsServer? = nil, progress: (String) -> Void = { _ in },
        permission: @escaping @Sendable (AgentPermissionRequest) async -> String?
    ) async throws -> CodexAppServerSession {
        let program = try await codexProgram(on: host, in: folder, progress: progress)
        progress(String(localized: "Starting Codex…"))
        let session = try CodexAppServerSession(launch: host.launch("\(program) app-server" + (tools?.codexOptions ?? ""), in: folder), folder: folder, permission: permission)
        try await session.connect()
        return session
    }

    /// The command that runs Codex on the host: `codex` when it has one, else the path of OpenAI's build.
    func codexProgram(on host: any ProjectHost, in folder: String, progress: (String) -> Void = { _ in }) async throws -> String {
        let own = try await host.run("command -v codex >/dev/null && echo yes || echo no", in: folder, timeout: .seconds(30)).output
        if own.contains("yes") { return "codex" }
        let agent = AgentCatalog.codex
        let uname = try await host.run("uname -sm", in: folder, timeout: .seconds(30)).output
        guard let platform = AgentCatalog.platform(uname: uname), case .binary(let builds) = agent.distribution, let build = builds[platform] else {
            throw HostFailure(String(localized: "Codex has no build for this host (\(uname.trimmingCharacters(in: .whitespacesAndNewlines)))."))
        }
        if !(try await host.run(agent.checkScript(platform: platform), in: folder, timeout: .seconds(30)).output.contains("yes")) {
            guard let script = agent.installScript(platform: platform) else { throw HostFailure(String(localized: "Codex has no build for this host.")) }
            progress(String(localized: "Installing Codex…"))
            let result = try await install(agent, script: script, on: host, in: folder, progress: progress)
            guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        return "\"\(agent.installFolder)/\(build.command.hasPrefix("./") ? String(build.command.dropFirst(2)) : build.command)\""
    }

    /// The OpenAI key given for Codex: on its card now, or earlier on the codex-acp adapter's.
    var codexKey: String? {
        apiKey(for: AgentCatalog.codex) ?? AgentCatalog.builtIn.first { $0.id == "codex-acp" }.flatMap { apiKey(for: $0) }
    }

    private func isNPX(_ agent: ExternalAgent, on platform: String) -> Bool {
        if case .npx = agent.distribution(for: platform) { true } else { false }
    }
}
