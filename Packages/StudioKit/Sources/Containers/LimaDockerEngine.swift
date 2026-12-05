import Foundation
import Updates

/// Docker Engine in a Linux machine of Lima's (lima-vm.io) on Apple's Virtualization framework — Docker's own
/// `dockerd`, from Lima's docker-rootful template — with Rosetta for amd64 images, virtiofs for this Mac's folders
/// (the home folder writable, as bind mounts need), and its socket forwarded to this Mac.
public struct LimaDockerEngine: ContainerEngine {
    /// Lima from its GitHub releases, the whole tree it needs (`bin/limactl`, its guest agents, templates).
    public static func tool(in folder: URL? = nil) -> ReleaseTool {
        let name: @Sendable (String) -> String = { tag in "lima-\(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag)-Darwin-arm64.tar.gz" }
        if let folder { return ReleaseTool(repository: "lima-vm/lima", command: "limactl", folder: folder, treeExecutable: "bin/limactl", assetName: name) }
        return ReleaseTool(repository: "lima-vm/lima", command: "limactl", folder: "tools/lima", treeExecutable: "bin/limactl", assetName: name)
    }

    /// Lima's machines and their sockets: short and without spaces, as Unix sockets' paths must be.
    public static let defaultHome = URL.homeDirectory.appending(path: ".ai-studio/lima")

    let lima: ReleaseTool
    let home: URL
    let instance: String
    let runner: any CommandRunning

    public init(lima: ReleaseTool = Self.tool(), home: URL = Self.defaultHome, instance: String = "docker",
                runner: any CommandRunning = ProcessCommandRunner()) {
        self.lima = lima
        self.home = home
        self.instance = instance
        self.runner = runner
    }

    public var socket: URL { home.appending(path: "\(instance)/sock/docker.sock") }

    var environment: [String: String] { ["LIMA_HOME": home.path(percentEncoded: false)] }

    private func limactl(_ arguments: [String], line: (@Sendable (String) -> Void)? = nil) async throws -> (status: Int32, output: String) {
        guard let installed = lima.installed() else { throw EngineError("Lima isn’t installed yet.") }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return try await runner.run(installed.executable, arguments, environment: environment, line: line)
    }

    public func state() async -> EngineState {
        guard lima.installed() != nil else { return .notInstalled }
        guard let result = try? await limactl(["list", "--json"]), result.status == 0 else { return .failed("limactl list failed.") }
        return Self.state(of: instance, in: result.output)
    }

    /// The machine's state from `limactl list --json`, a JSON object per line.
    static func state(of instance: String, in output: String) -> EngineState {
        for line in output.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["name"] as? String == instance else { continue }
            switch object["status"] as? String {
            case "Running": return .running
            case "Stopped": return .stopped
            case let other?: return .failed("The machine is \(other).")
            case nil: return .failed("The machine’s state is unknown.")
            }
        }
        return .notCreated
    }

    /// `limactl start` for a machine that exists, or the one making it.
    static func startArguments(instance: String, creating: Bool, resources: EngineResources) -> [String] {
        guard creating else { return ["start", "--tty=false", instance] }
        return ["start", "--name=\(instance)", "--tty=false", "--vm-type=vz", "--rosetta", "--mount-type=virtiofs", "--mount-writable",
                "--cpus=\(resources.cpus)", "--memory=\(resources.memoryGiB)", "--disk=\(resources.diskGiB)", "template:docker-rootful"]
    }

    public func start(_ resources: EngineResources, progress: @escaping @Sendable (String) -> Void) async throws {
        let creating = await state() == .notCreated
        let arguments = Self.startArguments(instance: instance, creating: creating, resources: resources)
        let result = try await limactl(arguments) { line in progress(Self.plain(line)) }
        guard result.status == 0 else {
            let last = result.output.split(separator: "\n").suffix(3).map { Self.plain(String($0)) }.joined(separator: "\n")
            throw EngineError(last.isEmpty ? "Lima couldn’t start the machine." : last)
        }
    }

    public func stop() async throws {
        let result = try await limactl(["stop", instance])
        guard result.status == 0 else { throw EngineError(Self.plain(result.output.split(separator: "\n").last.map(String.init) ?? "Lima couldn’t stop the machine.")) }
    }

    public func remove() async throws {
        let result = try await limactl(["delete", "--force", instance])
        guard result.status == 0 else { throw EngineError(Self.plain(result.output.split(separator: "\n").last.map(String.init) ?? "Lima couldn’t delete the machine.")) }
    }

    /// Lima's log line as a person reads it: `time="…" level=info msg="Downloading…"` → `Downloading…`.
    static func plain(_ line: String) -> String {
        guard let range = line.range(of: "msg=\"") else { return line.trimmingCharacters(in: .whitespaces) }
        var message = line[range.upperBound...]
        if let end = message.range(of: "\"", options: .backwards) { message = message[..<end.lowerBound] }
        return message.replacingOccurrences(of: "\\\"", with: "\"")
    }
}

/// Docker CLI's plugins from their GitHub releases, for `docker compose` and `docker buildx` without Docker Desktop.
public enum DockerPlugins {
    public static func compose(in folder: URL? = nil) -> ReleaseTool {
        let name: @Sendable (String) -> String = { _ in "docker-compose-darwin-aarch64" }
        if let folder { return ReleaseTool(repository: "docker/compose", command: "docker-compose", folder: folder, assetName: name) }
        return ReleaseTool(repository: "docker/compose", command: "docker-compose", folder: "tools/docker-compose", assetName: name)
    }

    public static func buildx(in folder: URL? = nil) -> ReleaseTool {
        let name: @Sendable (String) -> String = { tag in "buildx-\(tag).darwin-arm64" }
        if let folder { return ReleaseTool(repository: "docker/buildx", command: "docker-buildx", folder: folder, assetName: name) }
        return ReleaseTool(repository: "docker/buildx", command: "docker-buildx", folder: "tools/docker-buildx", assetName: name)
    }
}
