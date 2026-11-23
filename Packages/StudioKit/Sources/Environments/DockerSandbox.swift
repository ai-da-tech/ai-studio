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
            return parseDaemonStatus(Data(result.output.utf8))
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

    /// Starts `sandboxd`.
    public static func startDaemon() async throws {
        try await checked(["daemon", "start"], timeout: .seconds(120))
    }

    /// Runs `sbx` without prompts, with the tools' folders on its PATH.
    package static func run(_ arguments: [String], timeout: Duration = .seconds(120)) async throws -> ProcessOutput {
        guard let executable else { throw Failure(output: String(localized: "Docker Sandboxes (sbx) isn’t installed on this Mac.")) }
        return try await ProcessRunner.run(executable, ["--no-input"] + arguments, environment: ["PATH": ProcessRunner.toolPath], timeout: timeout, limit: 50_000)
    }

    /// Runs `sbx` and returns its output, or throws what it said when it fails.
    @discardableResult
    package static func checked(_ arguments: [String], timeout: Duration = .seconds(120)) async throws -> String {
        let result = try await run(arguments, timeout: timeout)
        guard result.status == 0, !result.timedOut else { throw Failure(output: result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct Failure: LocalizedError {
        public let output: String
        public var errorDescription: String? {
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? String(localized: "sbx failed.") : text
        }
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

    public init(project: Project) {
        self.project = project
    }

    /// `ai-studio-<name>`: what `sbx ls` shows. Letters, digits, hyphens and periods, as sbx requires.
    public var name: String {
        Self.name(projectName: project.name, id: project.id)
    }

    package static func name(projectName: String, id: UUID) -> String {
        let slug = projectName.lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        let short = id.uuidString.lowercased().prefix(6)
        return slug.isEmpty ? "ai-studio-\(short)" : "ai-studio-\(slug.prefix(40))-\(short)"
    }

    public var kit: String {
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
                URL.applicationSupportDirectory.appending(path: "AI Studio/Checkouts/\(name)/\(repository.name)", directoryHint: .isDirectory)
            }
        }
    }

    public func state() async throws -> State {
        let output = try await DockerSandboxes.checked(["ls", "--json"], timeout: .seconds(15))
        return Self.state(of: name, inList: Data(output.utf8))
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
    public func create(progress: @Sendable (String) -> Void = { _ in }) async throws {
        let folders = hostFolders
        for (repository, folder) in zip(project.repositories, folders) {
            if case .repository(let url) = repository.source, !FileManager.default.fileExists(atPath: folder.path) {
                progress(String(localized: "Cloning \(repository.name)…"))
                try await GitClone.clone(url, into: folder)
            }
        }
        guard let main = folders.first else { throw DockerSandboxes.Failure(output: String(localized: "The project has no repository.")) }
        let isRepository = FileManager.default.fileExists(atPath: main.appending(path: ".git").path)
        progress(String(localized: "Creating the sandbox…"))
        try await DockerSandboxes.checked(
            ["create", "--name", name, "--no-progress"] + (isRepository ? ["--clone"] : []) + [kit]
                + folders.map { $0.path(percentEncoded: false) },
            timeout: .seconds(1800)
        )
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
