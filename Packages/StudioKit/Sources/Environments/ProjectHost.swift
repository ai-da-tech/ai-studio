import BuiltinTools
import Foundation
import Store

/// Where a project's files live and its commands run: this Mac, an SSH host or a Docker Sandbox. Agent tools,
/// the file tree and the editor work through it, so they behave the same wherever the project is.
public protocol ProjectHost: Sendable {
    /// Runs `command` in a login shell in `folder`.
    func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput
    func read(_ path: String) async throws -> Data
    func write(_ data: Data, to path: String) async throws
    /// A folder's entries, folders first; names of folders end in `/`.
    func list(_ folder: String) async throws -> [String]
    /// Starts a shell script in `folder` and streams its output while it runs, such as a server or a build.
    func start(_ script: String, in folder: String) -> RunningCommand
}

public struct CommandOutput: Sendable, Equatable {
    public let status: Int32
    public let output: String
    public let timedOut: Bool

    public init(status: Int32, output: String, timedOut: Bool = false) {
        self.status = status
        self.output = output
        self.timedOut = timedOut
    }
}

public struct HostFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Builds the host of a project's environment.
public enum ProjectHosts {
    public static func host(for project: Project) -> any ProjectHost {
        switch project.environment {
        case .local: LocalHost()
        case .ssh(let host): SSHHost(host: host)
        case .sandbox: SandboxHost(name: ProjectSandbox(project: project).name)
        }
    }

    /// The repositories' folders as the host sees them.
    public static func folders(of project: Project) -> [String] {
        switch project.environment {
        case .local, .ssh:
            project.repositories.map(\.path).filter { !$0.isEmpty }
        case .sandbox:
            // sbx mounts or clones workspaces at the paths they have on the Mac.
            ProjectSandbox(project: project).hostFolders.map { $0.path(percentEncoded: false) }
        }
    }
}

/// A command line with each word quoted for a POSIX shell.
enum Shell {
    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Lists a folder: one entry per line, hidden ones included, folders marked with a trailing `/` —
    /// `ls -1Ap`, which macOS and Linux agree on.
    static func listing(_ folder: String) -> String {
        "cd \(quote(folder)) && ls -1Ap"
    }

    static func parseListing(_ output: String) -> [String] {
        output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            .sorted { ($0.hasSuffix("/") ? 0 : 1, $0.lowercased()) < ($1.hasSuffix("/") ? 0 : 1, $1.lowercased()) }
    }
}

// MARK: This Mac

public struct LocalHost: ProjectHost {
    public init() {}

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        let result = try await ProcessRunner.run(
            "/bin/zsh", ["-l", "-c", command],
            in: URL(filePath: folder, directoryHint: .isDirectory),
            environment: ["PATH": ProcessRunner.toolPath], timeout: timeout
        )
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        try Data(contentsOf: URL(filePath: path))
    }

    public func write(_ data: Data, to path: String) async throws {
        let url = URL(filePath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public func list(_ folder: String) async throws -> [String] {
        let urls = try FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: [.isDirectoryKey])
        return Shell.parseListing(urls.map { url in
            ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) ? url.lastPathComponent + "/" : url.lastPathComponent
        }.joined(separator: "\n"))
    }
}

// MARK: SSH

/// A host from `~/.ssh/config`, reached with the user's `ssh` and keys. One connection is kept open and shared
/// (ControlMaster), so each command doesn't pay for a new handshake. Never asks for a password: keys only.
public struct SSHHost: ProjectHost {
    public let host: String

    public init(host: String) {
        self.host = host
    }

    /// `ssh`'s options: no prompts, a shared connection kept for ten minutes.
    var options: [String] {
        // A short path: a Unix socket's may not exceed 104 bytes, and macOS's temporary folder alone is half that.
        // `ssh` expands the `~` and makes `%C` a hash of the connection.
        let socket = "~/.ssh/ais-%C"
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=15",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(socket)",
            "-o", "ControlPersist=600",
        ]
    }

    /// The arguments for running `command` on the host in a login shell.
    func arguments(for command: String) -> [String] {
        options + [host, "--", "sh -lc " + Shell.quote(command)]
    }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        let result = try await ProcessRunner.run(
            "/usr/bin/ssh", arguments(for: "cd \(Shell.quote(folder)) && \(command)"),
            timeout: timeout
        )
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        // Base64, so any file survives the trip as text.
        let result = try await ProcessRunner.run("/usr/bin/ssh", arguments(for: "base64 < \(Shell.quote(path))"), timeout: .seconds(120), limit: 50_000_000)
        guard result.status == 0, let data = Data(base64Encoded: result.output.filter { !$0.isWhitespace }) else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        let encoded = data.base64EncodedString()
        let folder = (path as NSString).deletingLastPathComponent
        let command = "mkdir -p \(Shell.quote(folder)) && printf %s \(Shell.quote(encoded)) | base64 -d > \(Shell.quote(path))"
        guard encoded.count < 900_000 else { throw HostFailure("The file is too large to write over SSH this way (\(data.count) bytes).") }
        let result = try await ProcessRunner.run("/usr/bin/ssh", arguments(for: command), timeout: .seconds(120))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func list(_ folder: String) async throws -> [String] {
        let result = try await ProcessRunner.run("/usr/bin/ssh", arguments(for: Shell.listing(folder)), timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Shell.parseListing(result.output)
    }
}

// MARK: Docker Sandbox

/// A project's Docker Sandbox: commands and files through `sbx exec`, which starts the sandbox if it is stopped.
public struct SandboxHost: ProjectHost {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    func arguments(for command: String) -> [String] {
        ["exec", name, "sh", "-lc", command]
    }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        let result = try await DockerSandboxes.run(arguments(for: "cd \(Shell.quote(folder)) && \(command)"), timeout: timeout)
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        let result = try await DockerSandboxes.run(arguments(for: "base64 < \(Shell.quote(path))"), timeout: .seconds(120))
        guard result.status == 0, let data = Data(base64Encoded: result.output.filter { !$0.isWhitespace }) else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        let encoded = data.base64EncodedString()
        guard encoded.count < 900_000 else { throw HostFailure("The file is too large to write into the sandbox this way (\(data.count) bytes).") }
        let folder = (path as NSString).deletingLastPathComponent
        let command = "mkdir -p \(Shell.quote(folder)) && printf %s \(Shell.quote(encoded)) | base64 -d > \(Shell.quote(path))"
        let result = try await DockerSandboxes.run(arguments(for: command), timeout: .seconds(120))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func list(_ folder: String) async throws -> [String] {
        let result = try await DockerSandboxes.run(arguments(for: Shell.listing(folder)), timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Shell.parseListing(result.output)
    }
}
