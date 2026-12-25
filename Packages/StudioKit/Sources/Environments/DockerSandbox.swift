import BuiltinTools
import Foundation
import Store

/// Docker Sandboxes on this Mac, through its `sbx` command: whether it is installed and its `sandboxd` daemon runs.
public enum DockerSandboxes {
    public enum Status: Equatable, Sendable {
        /// No `sbx` command.
        case notInstalled
        /// `sbx` is there, but its daemon doesn't run.
        case stopped(detail: String)
        case running
    }

    /// The `sbx` command, as Homebrew installs it.
    public static var executable: String? {
        ["/opt/homebrew/bin/sbx", "/usr/local/bin/sbx"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func status() async -> Status {
        guard executable != nil else { return .notInstalled }
        do {
            let result = try await run(["daemon", "status", "--json"], timeout: .seconds(15))
            return parseDaemonStatus(jsonPart(of: result.output))
        } catch {
            return .stopped(detail: error.localizedDescription)
        }
    }

    /// What `sbx daemon status --json` said.
    package static func parseDaemonStatus(_ data: Data) -> Status {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let status = (object?["status"] as? String)?.lowercased() ?? ""
        return status == "running" ? .running : .stopped(detail: status.isEmpty ? String(decoding: data, as: UTF8.self) : status)
    }

    /// The JSON in what sbx printed: the first whole object or array that isn't one of its log lines. sbx may print
    /// a notice or log lines before it, and after it a box saying an update is available.
    package static func jsonPart(of text: String) -> Data {
        let characters = Array(text)
        var from = characters.startIndex
        while let start = characters[from...].firstIndex(where: { $0 == "{" || $0 == "[" }) {
            let end = balancedEnd(characters, from: start)
            let part = Data(String(characters[start..<(end ?? characters.endIndex)]).utf8)
            // sbx logs to the same output as JSON lines ({"time", "level", "msg"}): the answer is past them.
            guard let end, isLogLine(part) else { return part }
            from = end
        }
        return Data(text.utf8)
    }

    /// Where the JSON value starting at `start` ends (one past its last character), string-aware.
    private static func balancedEnd(_ characters: [Character], from start: Int) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        for index in start..<characters.count {
            let character = characters[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{", "[": depth += 1
            case "}", "]":
                depth -= 1
                if depth == 0 { return index + 1 }
            default: break
            }
        }
        return nil
    }

    private static func isLogLine(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["level"] is String && object["msg"] is String && object["time"] != nil
    }

    /// Runs an sbx command that answers in JSON, and gives the JSON.
    package static func json(_ arguments: [String], timeout: Duration = .seconds(30)) async throws -> Data {
        let result = try await run(arguments, timeout: timeout)
        guard result.status == 0, !result.timedOut else { throw Failure(output: result.output) }
        return jsonPart(of: result.output)
    }

    /// Background operations can use an already running daemon in either startup mode.
    public static func ensureDaemon() async throws {
        if await status() == .running { return }
        try Task.checkCancellation()
        guard EngineStartup.sandboxes.automatic() else {
            throw HostFailure(String(localized: "Manual startup is enabled. Start the daemon in Sandboxes first."))
        }
        try await startDaemon()
    }

    @MainActor private static var daemonLaunch: Task<Void, Error>?
    @MainActor private static var quitting = false

    @MainActor public static func beginShutdown() {
        quitting = true
        daemonLaunch?.cancel()
    }

    @MainActor public static func waitForLaunch() async {
        _ = await daemonLaunch?.result
    }

    /// Coalesce launches requested by the app, a project and the Start button.
    @MainActor public static func startDaemon() async throws {
        try Task.checkCancellation()
        guard !quitting else { throw CancellationError() }
        if let daemonLaunch { return try await daemonLaunch.value }
        let launch = Task {
            try Task.checkCancellation()
            _ = try await checked(["daemon", "start"], timeout: .seconds(120))
        }
        daemonLaunch = launch
        defer { daemonLaunch = nil }
        try await launch.value
    }

    /// Stops `sandboxd`, and with it every sandbox it runs.
    public static func stopDaemon(timeout: Duration = .seconds(30)) async throws {
        try await checked(["daemon", "stop"], timeout: timeout)
    }

    /// Runs `sbx` without prompts, with the tools' folders on its PATH.
    package static func run(_ arguments: [String], timeout: Duration = .seconds(120), input: Data? = nil, limit: Int = 50_000,
                            environment: [String: String] = [:]) async throws -> ProcessOutput {
        guard let executable else { throw Failure(output: String(localized: "Docker Sandboxes (sbx) isn’t installed on this Mac.")) }
        return try await ProcessRunner.run(executable, ["--no-input"] + arguments, environment: environment.merging(["PATH": pathWithoutDocker]) { _, path in path },
                                           timeout: timeout, limit: limit, input: input)
    }

    /// The tools' PATH without the folders that hold `docker`: with a docker CLI on its PATH, sbx builds a kit
    /// with it and needs Docker Desktop running; without one it builds in its own builder sandbox.
    static var pathWithoutDocker: String {
        ProcessRunner.toolPath.split(separator: ":").filter { folder in
            !FileManager.default.isExecutableFile(atPath: "\(folder)/docker")
        }.joined(separator: ":")
    }

    /// Whether sbx keeps a secret for `service` (`anthropic`, `openai`…): names only, never values.
    public static func hasSecret(_ service: String) async -> Bool {
        guard let result = try? await run(["secret", "ls"], timeout: .seconds(20)) else { return false }
        return result.output.split(whereSeparator: \.isNewline).contains { line in
            line.split(whereSeparator: \.isWhitespace).contains { $0.lowercased() == service }
        }
    }

    /// Keeps an API key for `service` in sbx, which hands it to every sandbox's requests through its proxy;
    /// the key goes in on standard input, never on a command line, and never enters a sandbox.
    public static func setSecret(_ service: String, key: String) async throws {
        let result = try await run(["secret", "set", service], timeout: .seconds(60), input: Data((key + "\n").utf8))
        guard result.status == 0 else { throw Failure(output: result.output) }
    }

    /// What sandboxes see in place of the Claude subscription token: the proxy puts the real one into requests
    /// to Anthropic's API. Fixed, so AI Studio can set it in sandboxes made before the token was saved.
    public static let claudeTokenPlaceholder = "sk-ant-oat01-ai-studio-placeholder"

    /// Keeps a Claude subscription token (from `claude setup-token`) for sandboxes: Claude Code reads
    /// `CLAUDE_CODE_OAUTH_TOKEN`, which holds the placeholder; the token goes in on standard input.
    public static func setClaudeToken(_ token: String) async throws {
        try await setPlaceholderSecret(token, host: "api.anthropic.com", variable: "CLAUDE_CODE_OAUTH_TOKEN", placeholder: claudeTokenPlaceholder)
    }

    /// Keeps `value` with sbx for requests to `host`: inside a sandbox `variable` holds `placeholder`, and the
    /// sandbox's proxy swaps in the value on its way out. The value goes in on standard input and never enters a
    /// sandbox; setting it again replaces the old one.
    public static func setPlaceholderSecret(_ value: String, host: String, variable: String, placeholder: String) async throws {
        _ = try? await run(["secret", "rm", "--placeholder", placeholder, "-f"], timeout: .seconds(30))
        let result = try await run([
            "secret", "set-custom", "--host", host, "--env", variable, "--placeholder", placeholder, "--value-stdin",
        ], timeout: .seconds(60), input: Data((value.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8))
        guard result.status == 0 else { throw Failure(output: result.output) }
    }

    /// Whether a Claude subscription token is kept for sandboxes.
    public static func hasClaudeToken() async -> Bool {
        guard let result = try? await run(["secret", "ls"], timeout: .seconds(20)) else { return false }
        return result.output.contains(claudeTokenPlaceholder)
    }

    /// A sandbox of the `claude` kit with no workspace, where `claude setup-token` runs for a subscription
    /// login; removed once the token is saved.
    public static let claudeLoginSandbox = "ai-studio-claude-login"

    public static func prepareClaudeLogin() async throws {
        try await ensureDaemon()
        let list = try await json(["ls", "--json"], timeout: .seconds(20))
        if ProjectSandbox.state(of: claudeLoginSandbox, inList: list) == .notCreated {
            try await checked(["create", "--name", claudeLoginSandbox, "--no-progress", "claude"], timeout: .seconds(900))
        }
    }

    public static func removeClaudeLogin() async {
        _ = try? await run(["rm", "--force", claudeLoginSandbox], timeout: .seconds(120))
    }

    /// Where an agent that logs in inside its sandbox (Kiro) signs in: the project sandboxes of its kit already made,
    /// or a sandbox of its own, `ai-studio-<kit>-login`, made when there is none.
    public static func loginSandbox(kit: String) -> String { "ai-studio-\(kit)-login" }

    /// The names of the agent sandboxes of `kit` in `sbx ls --json` output (`ai-studio-<project>-<kit>`), by name.
    package static func agentSandboxes(kit: String, inList data: Data) -> [String] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in ["name", "Name", "sandbox", "id"].lazy.compactMap { entry[$0] as? String }.first }
            .filter { ($0.hasPrefix("ai-studio-") && $0.hasSuffix("-\(kit)") || $0 == loginSandbox(kit: kit)) && $0 != claudeLoginSandbox }
            .sorted()
    }

    /// The sandboxes `kit`'s agent can be signed in to, made first when there are none.
    public static func sandboxesForLogin(kit: String) async throws -> [String] {
        try await ensureDaemon()
        let list = try await json(["ls", "--json"], timeout: .seconds(20))
        let found = agentSandboxes(kit: kit, inList: list)
        if !found.isEmpty { return found }
        let name = loginSandbox(kit: kit)
        try await checked(["create", "--name", name, "--no-progress", kit], timeout: .seconds(900))
        return [name]
    }

    /// Whether `kiro-cli whoami` says Kiro is signed in: true on a clean exit, false when it says it isn't,
    /// nil when it failed some other way (no kiro-cli there, a stopped daemon).
    package static func kiroSignedIn(status: Int32, output: String) -> Bool? {
        let text = output.lowercased()
        if text.contains("not logged in") || text.contains("not signed in") { return false }
        return status == 0 ? true : nil
    }

    /// Whether Kiro is signed in in any existing sandbox of its kit: nil when there is none, or none could say.
    /// It makes no sandbox, and asks each sandbox only now, not when a page opens.
    public static func kiroSignedIn(kit: String) async throws -> Bool? {
        try await ensureDaemon()
        let names = agentSandboxes(kit: kit, inList: try await json(["ls", "--json"], timeout: .seconds(20)))
        var answers: [Bool] = []
        for name in names {
            guard let result = try? await run(["exec", name, "kiro-cli", "whoami"], timeout: .seconds(60)), !result.timedOut,
                  let signedIn = kiroSignedIn(status: result.status, output: result.output) else { continue }
            answers.append(signedIn)
        }
        return answers.isEmpty ? nil : answers.contains(true)
    }

    /// `sbx` with `arguments`, for a terminal inside AI Studio.
    public static func launch(_ arguments: [String]) throws -> ProcessLaunch {
        guard let executable else { throw Failure(output: String(localized: "Docker Sandboxes (sbx) isn’t installed on this Mac.")) }
        return ProcessLaunch(executable: executable, arguments: arguments, environment: ["PATH": pathWithoutDocker])
    }

    /// Forgets the service's login kept by sbx — its OAuth tokens and API key, and for Anthropic the Claude
    /// subscription token too.
    public static func signOut(_ service: String) async throws {
        let result = try await run(["secret", "rm", service, "-f"], timeout: .seconds(30))
        if service == "anthropic" {
            _ = try? await run(["secret", "rm", "--placeholder", claudeTokenPlaceholder, "-f"], timeout: .seconds(30))
        }
        if result.status != 0, await hasSecret(service) { throw Failure(output: result.output) }
    }

    /// Runs `sbx` and returns its output, or throws what it said when it fails.
    @discardableResult
    package static func checked(_ arguments: [String], timeout: Duration = .seconds(120), environment: [String: String] = [:]) async throws -> String {
        let result = try await run(arguments, timeout: timeout, environment: environment)
        guard result.status == 0, !result.timedOut else { throw Failure(output: result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct Failure: LocalizedError {
        public let output: String
        public var errorDescription: String? {
            // sbx's log lines (JSON, or `WARN: …`) come before what it says went wrong.
            let said = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
                !line.isEmpty && !isLogLine(Data(line.utf8)) && !["WARN:", "ERROR:", "INFO:", "DEBUG:"].contains { line.hasPrefix($0) }
            }
            let text = said.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines) : said.joined(separator: "\n")
            return text.isEmpty ? String(localized: "sbx failed.") : text
        }

        /// sbx has no Docker sign-in, or its sign-in ran out: `sbx login` again.
        public var needsLogin: Bool { output.contains("not signed in to Docker") }
    }

    /// A Terminal window running `sbx login`, for when sbx's Docker sign-in has run out.
    public static func loginScript() throws -> URL {
        guard let executable else { throw Failure(output: String(localized: "Docker Sandboxes (sbx) isn’t installed on this Mac.")) }
        let script = FileManager.default.temporaryDirectory.appending(path: "ai-studio-sbx-login.command")
        try "#!/bin/zsh\n'\(executable)' login\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path(percentEncoded: false))
        return script
    }
}

/// A project's Docker Sandbox: a microVM named after the project, created from an sbx kit. For a git
/// repository it works on a private in-sandbox clone (`sbx create --clone`); the agents' commits come back
/// through the `sandbox-<name>` git remote of the project's folder.
public struct ProjectSandbox: Sendable {
    public enum State: Equatable, Sendable {
        case notCreated
        case running
        case stopped
        /// sbx reported something else.
        case other(String)
    }

    public let project: Project
    /// A command-line agent's kit (`claude`, `codex`…): that agent's own sandbox over the same repositories.
    public let agentKit: String?

    public init(project: Project, agentKit: String? = nil) {
        self.project = project
        self.agentKit = agentKit
    }

    /// `ai-studio-<name>`, and `-<kit>` for an agent's own: what `sbx ls` shows. Letters, digits, hyphens and
    /// periods, as sbx requires.
    public var name: String {
        Self.name(projectName: project.name, id: project.id) + (agentKit.map { "-\($0)" } ?? "")
    }

    package static func name(projectName: String, id: UUID) -> String {
        let slug = projectName.lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        let short = id.uuidString.lowercased().prefix(6)
        return slug.isEmpty ? "ai-studio-\(short)" : "ai-studio-\(slug.prefix(40))-\(short)"
    }

    public var kit: String {
        if let agentKit { return agentKit }
        if case .sandbox(let kit) = project.environment, !kit.isEmpty { return kit }
        return "shell"
    }

    /// The folders on this Mac the sandbox is made from, one per repository: a repository's own folder, or
    /// where one from a git URL is checked out for it.
    public var hostFolders: [URL] {
        project.repositories.map { repository in
            switch repository.source {
            case .folder(let path):
                URL(filePath: path, directoryHint: .isDirectory)
            case .repository:
                URL.applicationSupportDirectory.appending(path: "AI Studio/Checkouts/\(Self.name(projectName: project.name, id: project.id))/\(repository.name)", directoryHint: .isDirectory)
            }
        }
    }

    public func state() async throws -> State {
        Self.state(of: name, inList: try await DockerSandboxes.json(["ls", "--json"], timeout: .seconds(15)))
    }

    /// The sandbox's state in `sbx ls --json` output; read leniently, as the list's fields may grow.
    package static func state(of name: String, inList data: Data) -> State {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return .notCreated }
        func string(_ entry: [String: Any], _ keys: [String]) -> String? {
            keys.lazy.compactMap { entry[$0] as? String }.first
        }
        guard let entry = list.first(where: { string($0, ["name", "Name", "sandbox", "id"]) == name }) else { return .notCreated }
        let status = string(entry, ["status", "Status", "state", "State"])?.lowercased() ?? ""
        switch status {
        case "running", "ready", "active": return .running
        case "stopped", "exited", "created": return .stopped
        default: return .other(status)
        }
    }

    /// Creates the sandbox. Repositories from git URLs are first cloned on this Mac, so the user's credentials
    /// stay here. The main repository becomes a private clone inside the sandbox when it is a git repository;
    /// the others join it as further workspaces.
    public func create(defaults: SandboxDefaults = .current, progress: @Sendable (String) -> Void = { _ in }) async throws {
        let folders = hostFolders
        for (repository, folder) in zip(project.repositories, folders) {
            if case .repository(let url) = repository.source, !FileManager.default.fileExists(atPath: folder.path) {
                progress(String(localized: "Cloning \(repository.name)…"))
                try await GitClone.clone(url, into: folder)
            }
        }
        guard let main = folders.first else { throw DockerSandboxes.Failure(output: String(localized: "The project has no repository.")) }
        let isRepository = FileManager.default.fileExists(atPath: main.appending(path: ".git").path)
        // The languages' toolchains and debuggers, by the project's files: downloaded built where they are
        // published, else built by sbx the first time.
        let kits = SandboxKits.needed(in: folders)
        let kitSources = try await SandboxKits.sources(for: kits)
        progress(kits.isEmpty ? String(localized: "Creating the sandbox…")
                 : String(localized: "Creating the sandbox with \(kits.map(\.title).formatted(.list(type: .and)))… The first time takes a while."))
        // A project that builds and runs images gets room for them in the sandbox's own Docker.
        let docker = defaults.dockerGiB(usesDocker: SandboxDefaults.usesDocker(folders)).map { ["DOCKER_SANDBOXES_DOCKER_SIZE": "\($0)g"] } ?? [:]
        func create(_ sources: [String]) async throws {
            try await DockerSandboxes.checked(
                ["create", "--name", name, "--no-progress"] + (isRepository ? ["--clone"] : []) + defaults.sandboxArguments
                    + sources.flatMap { ["--kit", $0] } + [kit]
                    + folders.map { $0.path(percentEncoded: false) },
                timeout: .seconds(3600), environment: docker
            )
        }
        do {
            try await create(kitSources)
        } catch where kitSources.contains(where: { $0.hasPrefix(SandboxKits.registry) }) {
            // A published kit that won't come (the registry unreachable, a source sbx doesn't allow): the kits'
            // own files instead.
            _ = try? await DockerSandboxes.run(["rm", "--force", name], timeout: .seconds(120))
            try await create(try SandboxKits.install(kits).map { $0.path(percentEncoded: false) })
        }
        if !defaults.allowedHosts.isEmpty {
            // On top of sbx's global policy; a host it can't take is said, the sandbox stays.
            do {
                try await DockerSandboxes.checked(["policy", "allow", "network", "--sandbox", name, defaults.allowedHosts.joined(separator: ",")])
            } catch {
                progress(String(localized: "The sandbox is made, but its allowed hosts weren’t added: \(error.localizedDescription)"))
            }
        }
        if isRepository { await WorkspaceSettings.bring([main.path(percentEncoded: false)], to: SandboxHost(name: name)) }
    }

    /// Runs `command` inside, starting the sandbox first if it is stopped.
    public func exec(_ command: [String], timeout: Duration = .seconds(120)) async throws -> String {
        try await DockerSandboxes.checked(["exec", name] + command, timeout: timeout)
    }

    public func start() async throws {
        _ = try await exec(["true"])
    }

    public func stop() async throws {
        try await DockerSandboxes.checked(["stop", name], timeout: .seconds(60))
    }

    /// Removes the sandbox; the project's folder on this Mac is untouched.
    public func remove() async throws {
        try await DockerSandboxes.checked(["rm", "--force", name], timeout: .seconds(120))
    }
}
