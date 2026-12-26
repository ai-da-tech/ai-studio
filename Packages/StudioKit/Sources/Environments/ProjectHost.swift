import BuiltinTools
import Foundation
import Secrets
import Store

/// Where a project's files live and its commands run: this Mac, an SSH host or a Docker Sandbox. Agent tools,
/// the file tree and the editor work through it, so they behave the same wherever the project is.
public protocol ProjectHost: Sendable {
    /// Runs `command` in a login shell in `folder`.
    func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput
    /// The same, keeping up to `limit` bytes of output instead of the usual 100 KB: for listings that must arrive whole.
    func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput
    func read(_ path: String) async throws -> Data
    func write(_ data: Data, to path: String) async throws
    /// A folder's entries, folders first; names of folders end in `/`.
    func list(_ folder: String) async throws -> [String]
    /// Starts a shell script in `folder` and streams its output while it runs, such as a server or a build.
    func start(_ script: String, in folder: String) -> RunningCommand
    /// How to start `command` in `folder` with its standard input and output for a protocol.
    func launch(_ command: String, in folder: String) -> ProcessLaunch
    /// How to reach `address:port` as the host sees it; nil when this Mac can connect to it directly.
    func tunnel(to address: String, port: Int) -> ProcessLaunch?
    /// Which host this is, the same for the same place each time: this Mac, an SSH host with its user and port, a
    /// sandbox or a container by name. Pages that read on a host compare it to see the project moved.
    var identity: String { get }
}

extension ProjectHost {
    /// Copies a file of the host to `local` on this Mac. Through `read` unless the host has its own way, for files
    /// of any size: a sandbox's `cp`.
    public func download(_ path: String, to local: URL) async throws {
        if let sandbox = self as? SandboxHost {
            _ = try await DockerSandboxes.checked(["cp", "\(sandbox.name):\(path)", local.path(percentEncoded: false)], timeout: .seconds(600))
        } else {
            try await read(path).write(to: local)
        }
    }

    /// Hosts without their own: the usual limit.
    public func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput {
        try await run(command, in: folder, timeout: timeout)
    }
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
    /// The host; an SSH password comes from `vault`.
    public static func host(for project: Project, vault: any SecretVault = KeychainVault()) -> any ProjectHost {
        switch project.environment {
        case .local: LocalHost()
        case .ssh(let host, let login): SSHHost(host: host, login: login, vault: vault)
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
    /// Puts per-user tool folders first on a remote PATH: Go's, Cargo's, pip's, .NET's and Flutter's, which
    /// login shells often leave out.
    static let toolPath = #"export PATH="$HOME/go/bin:$HOME/.go/bin:$HOME/.cargo/bin:$HOME/.local/bin:$HOME/.dotnet/tools:$HOME/.pub-cache/bin:$HOME/flutter/bin:$HOME/development/flutter/bin:$HOME/fvm/default/bin:$PATH"; "#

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

    public var identity: String { "local" }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        try await run(command, in: folder, timeout: timeout, limit: 100_000)
    }

    public func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput {
        let result = try await ProcessRunner.run(
            "/bin/zsh", ["-l", "-c", command],
            in: URL(filePath: folder, directoryHint: .isDirectory),
            environment: ["PATH": ProcessRunner.toolPath], timeout: timeout, limit: limit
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

/// A remote machine reached with the system's `ssh`: by a Host from `~/.ssh/config`, or by name with a user, a
/// port and a key file or password. One connection is kept open and shared (ControlMaster), so each command
/// doesn't pay for a new handshake. A password goes to `ssh` through a small askpass helper, from the
/// environment of that one process; it never reaches a file.
public struct SSHHost: ProjectHost {
    public let host: String
    public let login: SSHLogin?
    let password: String?

    public init(host: String, login: SSHLogin? = nil, password: String? = nil) {
        self.host = host
        self.login = login
        self.password = login?.method == .password ? password : nil
    }

    public var identity: String { "ssh:\(login?.user.map { $0 + "@" } ?? "")\(host):\(login?.port ?? 22)" }

    /// With the password, if any, read from `vault`.
    public init(host: String, login: SSHLogin?, vault: any SecretVault) {
        let password = login?.method == .password ? (try? vault.read(login!.passwordAccount(host: host))) ?? nil : nil
        self.init(host: host, login: login, password: password)
    }

    /// `ssh`'s options: a shared connection kept for ten minutes, the login as given, a new host's key accepted
    /// and remembered the first time (then checked as usual), and no prompts but the password's.
    public var options: [String] {
        // A short path: a Unix socket's may not exceed 104 bytes, and macOS's temporary folder alone is half that.
        // `ssh` expands the `~` and makes `%C` a hash of the connection (host, user and port).
        let socket = "~/.ssh/ais-%C"
        var options = [
            "-o", "BatchMode=\(password == nil ? "yes" : "no")",
            "-o", "ConnectTimeout=15",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(socket)",
            "-o", "ControlPersist=600",
        ]
        if let user = login?.user, !user.isEmpty { options += ["-l", user] }
        if let port = login?.port { options += ["-p", String(port)] }
        switch login?.method {
        case .key?:
            if let file = login?.keyFile, !file.isEmpty { options += ["-i", (file as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"] }
        case .password?:
            options += ["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "NumberOfPasswordPrompts=1"]
        case .agent?, nil:
            break
        }
        return options
    }

    /// Lets the shared connection go: its master takes no new sessions and ends once those still running — an
    /// agent's command — are done, so the next use connects afresh. Nothing happens if there is none.
    public func disconnect() async {
        _ = try? await ProcessRunner.run("/usr/bin/ssh", options + ["-O", "stop", host], environment: environment, timeout: .seconds(5), limit: 10_000, input: nil)
    }

    /// What `ssh` needs in its environment: for a password, the askpass helper and the password for it.
    public var environment: [String: String] {
        guard let password, let helper = SSHAskpass.helper else { return [:] }
        return ["SSH_ASKPASS": helper, "SSH_ASKPASS_REQUIRE": "force", "AIS_SSH_PASSWORD": password, "DISPLAY": ":0"]
    }

    /// The arguments for running `command` on the host in a login shell.
    func arguments(for command: String) -> [String] {
        options + [host, "--", "sh -lc " + Shell.quote(Shell.toolPath + command)]
    }

    private func ssh(_ command: String, timeout: Duration, limit: Int = 100_000, input: Data? = nil) async throws -> ProcessOutput {
        try await ProcessRunner.run("/usr/bin/ssh", arguments(for: command), environment: environment, timeout: timeout, limit: limit, input: input)
    }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        try await run(command, in: folder, timeout: timeout, limit: 100_000)
    }

    public func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput {
        let result = try await ssh("cd \(Shell.quote(folder)) && \(command)", timeout: timeout, limit: limit)
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        // Base64, so any file survives the trip as text.
        let result = try await ssh("base64 < \(Shell.quote(path))", timeout: .seconds(120), limit: 50_000_000)
        guard result.status == 0, let data = Data(base64Encoded: result.output.filter { !$0.isWhitespace }) else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        // On standard input, as base64: any size and any bytes, where the command line holds about 1 MB.
        let folder = (path as NSString).deletingLastPathComponent
        let command = "mkdir -p \(Shell.quote(folder)) && base64 -d > \(Shell.quote(path))"
        let result = try await ssh(command, timeout: .seconds(300), input: data.base64EncodedData(options: [.lineLength76Characters, .endLineWithLineFeed]))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func list(_ folder: String) async throws -> [String] {
        let result = try await ssh(Shell.listing(folder), timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Shell.parseListing(result.output)
    }
}

/// The askpass helper `ssh` runs for a password: it prints the one `AIS_SSH_PASSWORD` holds. Written once into
/// AI Studio's folder, readable and runnable by the user only; it holds no secret itself.
enum SSHAskpass {
    static let helper: String? = {
        let folder = URL.applicationSupportDirectory.appending(path: "AI Studio", directoryHint: .isDirectory)
        let url = folder.appending(path: "ssh-askpass")
        let script = "#!/bin/sh\nprintf '%s\\n' \"$AIS_SSH_PASSWORD\"\n"
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if (try? String(contentsOf: url, encoding: .utf8)) != script {
                try script.write(to: url, atomically: true, encoding: .utf8)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.path(percentEncoded: false)
        } catch {
            return nil
        }
    }()
}

// MARK: Docker Sandbox

/// A project's Docker Sandbox: commands and files through `sbx exec`, which starts the sandbox if it is stopped.
public struct SandboxHost: ProjectHost {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    public var identity: String { "sandbox:\(name)" }

    func arguments(for command: String) -> [String] {
        ["exec", name, "sh", "-lc", Shell.toolPath + command]
    }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        let result = try await DockerSandboxes.run(arguments(for: "cd \(Shell.quote(folder)) && \(command)"), timeout: timeout)
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        let command = "exec 3< \(Shell.quote(path)) && printf '\\n:studio-file:\\n' && base64 <&3 && printf '\\n:studio-end:\\n'"
        let result = try await DockerSandboxes.run(arguments(for: command), timeout: .seconds(120), limit: 50_000_000)
        guard result.status == 0, !result.timedOut else {
            // Diagnostics may follow a partial file. Never display its encoded contents as an error.
            if !result.timedOut, !result.output.contains(":studio-file:"), !result.output.isEmpty {
                throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            throw Self.incompleteRead(path)
        }
        return try Self.decodeFile(result.output, path: path)
    }

    private static func incompleteRead(_ path: String) -> HostFailure {
        HostFailure(String(localized: "Could not read the complete file from the sandbox: \(path)"))
    }

    // Startup notices can surround the payload. Inside it, reject any diagnostic or output clipping marker.
    static func decodeFile(_ output: String, path: String) throws -> Data {
        guard let start = output.range(of: ":studio-file:"),
              let end = output.range(of: ":studio-end:", range: start.upperBound..<output.endIndex) else {
            throw incompleteRead(path)
        }
        let bytes = output[start.upperBound..<end.lowerBound].utf8.filter { $0 != 10 && $0 != 13 }
        guard let data = Data(base64Encoded: Data(bytes)) else { throw incompleteRead(path) }
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        // On standard input (`exec -i`), as base64: any size, where the command line holds about 1 MB.
        let folder = (path as NSString).deletingLastPathComponent
        let command = "mkdir -p \(Shell.quote(folder)) && base64 -d > \(Shell.quote(path))"
        let result = try await DockerSandboxes.run(["exec", "-i"] + arguments(for: command).dropFirst(), timeout: .seconds(300),
                                                   input: data.base64EncodedData(options: [.lineLength76Characters, .endLineWithLineFeed]))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func list(_ folder: String) async throws -> [String] {
        let result = try await DockerSandboxes.run(arguments(for: Shell.listing(folder)), timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Shell.parseListing(result.output)
    }
}
