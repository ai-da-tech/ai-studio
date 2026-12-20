import CryptoKit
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

    /// The machine's kind: Apple silicon's own, fast, with Rosetta for amd64 images — or a whole x86_64 machine
    /// QEMU emulates, many times slower, where amd64 programs run as on an Intel server and a debugger can stop
    /// them (under Rosetta Delve's breakpoints are passed by).
    public enum Machine: String, Sendable, CaseIterable {
        case appleSilicon, intel

        public var instance: String { self == .appleSilicon ? "docker" : "docker-amd64" }
        /// Docker's name for the machine's CPU.
        public var architecture: String { self == .appleSilicon ? "arm64" : "amd64" }
    }

    let lima: ReleaseTool
    let home: URL
    let instance: String
    public let machine: Machine
    let runner: any CommandRunning
    /// Whether the machine's kernel is to hide SME (`arm64.nosme`): on a Mac with SME but not SVE (Apple M4 and
    /// later) arm64 Linux puts an SVE record in a signal's frame, and .NET 9's runtime, reading it when a debugger
    /// stops the program, runs an SVE instruction the processor hasn't and dies of SIGILL. Without SME the record
    /// isn't there; nothing else in the machine uses SME. Checked on an M4 Pro, 2026-12-12: .NET 9 under netcoredbg
    /// stops at its breakpoints and runs to the end.
    let hidesSME: Bool

    public init(lima: ReleaseTool = Self.tool(), home: URL = Self.defaultHome, machine: Machine = .appleSilicon,
                runner: any CommandRunning = ProcessCommandRunner(), hidesSME: Bool = Self.cpuHasSMEWithoutSVE) {
        self.lima = lima
        self.home = home
        self.machine = machine
        self.instance = machine.instance
        self.runner = runner
        self.hidesSME = hidesSME && machine == .appleSilicon
    }

    /// Whether this Mac's processor has SME but not SVE.
    public static var cpuHasSMEWithoutSVE: Bool {
        func has(_ name: String) -> Bool {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 && value != 0
        }
        return has("hw.optional.arm.FEAT_SME") && !has("hw.optional.arm.FEAT_SVE")
    }

    /// The grub setting that adds `arm64.nosme` to the kernel's command line, in a file of its own.
    static let noSMESetting = "/etc/default/grub.d/60-ai-studio-nosme.cfg"
    static let noSMEScript = #"printf '%s\n' '# AI Studio: no SME, so .NET 9 on arm64 survives a debugger stop' "#
        + #"'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT arm64.nosme"' > "# + noSMESetting + " && update-grub"

    /// QEMU's x86_64 emulator, which Lima runs an Intel machine with: Homebrew's (`brew install qemu`).
    public static var qemu: URL? {
        ["/opt/homebrew/bin/qemu-system-x86_64", "/usr/local/bin/qemu-system-x86_64"].map { URL(filePath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }

    public var socket: URL { home.appending(path: "\(instance)/sock/docker.sock") }

    /// The guest agent Lima puts into an x86_64 machine: not in Lima's own archive but in its release's
    /// additional guest agents, beside the ones it has (`share/lima`).
    public var guestAgent: URL? {
        guard let installed = lima.installed() else { return nil }
        let tree = installed.executable.deletingLastPathComponent().deletingLastPathComponent()
        return tree.appending(path: "share/lima/lima-guestagent.Linux-\(machine == .intel ? "x86_64" : "aarch64").gz")
    }

    /// Whether the machine has all it needs on this Mac: Lima, and for x86_64 QEMU and its guest agent.
    public var isReady: Bool {
        guard lima.installed() != nil else { return false }
        guard machine == .intel else { return true }
        return Self.qemu != nil && guestAgent.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } == true
    }

    /// The additional guest agents' archive in a Lima release as GitHub's API describes it, with its SHA-256.
    static func guestAgents(in json: Any, tag: String) -> (url: URL, sha256: String)? {
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let name = "lima-additional-guestagents-\(version)-Darwin-arm64.tar.gz"
        guard let release = json as? [String: Any],
              let asset = (release["assets"] as? [[String: Any]])?.first(where: { $0["name"] as? String == name }),
              let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
              let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else { return nil }
        let sha = String(digest.dropFirst("sha256:".count)).lowercased()
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return nil }
        return (url, sha)
    }

    /// Downloads the installed Lima's additional guest agents, checks their SHA-256 and puts the x86_64 one
    /// beside Lima's own.
    public func installGuestAgent(transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws {
        guard let installed = lima.installed(), let agent = guestAgent else { throw EngineError("Lima isn’t installed yet.") }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(lima.repository)/releases/tags/\(installed.tag)")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AI-Studio", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        guard response.statusCode == 200, let found = Self.guestAgents(in: try JSONSerialization.jsonObject(with: data), tag: installed.tag) else {
            throw EngineError("Lima \(installed.tag) has no x86_64 guest agent with its SHA-256 on GitHub.")
        }
        let (archive, download) = try await transport(URLRequest(url: found.url))
        guard download.statusCode == 200 else { throw EngineError("\(download.statusCode) downloading \(found.url.lastPathComponent).") }
        guard SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined() == found.sha256 else {
            throw EngineError("\(found.url.lastPathComponent) doesn’t match its SHA-256; nothing was installed.")
        }
        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory.appending(path: "lima-guestagents-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }
        let file = work.appending(path: "archive.tar.gz")
        try archive.write(to: file)
        let inside = "./share/lima/" + agent.lastPathComponent
        let result = try await ProcessCommandRunner().run(URL(filePath: "/usr/bin/tar"),
                                          ["-xzf", file.path(percentEncoded: false), "-C", work.path(percentEncoded: false), inside],
                                          environment: [:], line: nil)
        guard result.status == 0 else { throw EngineError("\(found.url.lastPathComponent) has no \(agent.lastPathComponent) in it.") }
        try? fileManager.removeItem(at: agent)
        try fileManager.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: work.appending(path: inside), to: agent)
    }

    /// Lima finds QEMU on PATH, which an app started from the Dock lacks Homebrew's folder in.
    var environment: [String: String] {
        var environment = ["LIMA_HOME": home.path(percentEncoded: false)]
        if machine == .intel, let qemu = Self.qemu {
            environment["PATH"] = qemu.deletingLastPathComponent().path(percentEncoded: false) + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
        }
        return environment
    }

    private func limactl(_ arguments: [String], line: (@Sendable (String) -> Void)? = nil) async throws -> (status: Int32, output: String) {
        guard let installed = lima.installed() else { throw EngineError("Lima isn’t installed yet.") }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return try await runner.run(installed.executable, arguments, environment: environment, line: line)
    }

    public func state() async -> EngineState {
        guard lima.installed() != nil else { return .notInstalled }
        guard let result = try? await limactl(["list", "--json"]), result.status == 0 else { return .failed("limactl list failed.") }
        let current = Self.state(of: instance, in: result.output)
        // A running Intel VM still needs shutdown after a Lima update replaced its guest agent.
        return current == .running || isReady ? current : .notInstalled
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
    static func startArguments(instance: String, creating: Bool, resources: EngineResources, machine: Machine = .appleSilicon) -> [String] {
        guard creating else { return ["start", "--tty=false", instance] }
        let kind = machine == .appleSilicon
            ? ["--vm-type=vz", "--rosetta", "--mount-type=virtiofs"]
            // QEMU emulating x86_64: no Rosetta or virtiofs there; the home folder shared over 9p.
            : ["--vm-type=qemu", "--arch=x86_64", "--mount-type=9p"]
        return ["start", "--name=\(instance)", "--tty=false"] + kind + ["--mount-writable",
                "--cpus=\(resources.cpus)", "--memory=\(resources.memoryGiB)", "--disk=\(resources.diskGiB)", "template:docker-rootful"]
    }

    public func start(_ resources: EngineResources, progress: @escaping @Sendable (String) -> Void) async throws {
        let creating = await state() == .notCreated
        let arguments = Self.startArguments(instance: instance, creating: creating, resources: resources, machine: machine)
        let result = try await limactl(arguments) { line in progress(Self.plain(line)) }
        guard result.status == 0 else {
            let last = result.output.split(separator: "\n").suffix(3).map { Self.plain(String($0)) }.joined(separator: "\n")
            throw EngineError(last.isEmpty ? "Lima couldn’t start the machine." : last)
        }
        if hidesSME { try await hideSME(progress: progress) }
    }

    /// Whether the running machine's kernel was started with `arm64.nosme`.
    func kernelHidesSME() async throws -> Bool {
        try await limactl(["shell", instance, "--", "grep", "-qw", "arm64.nosme", "/proc/cmdline"]).status == 0
    }

    /// Starts the kernel without SME, once: a machine whose kernel has SME gets the setting and starts again.
    func hideSME(progress: @escaping @Sendable (String) -> Void) async throws {
        guard try await !kernelHidesSME() else { return }
        progress("Turning SME off in the machine’s kernel, so debuggers can stop .NET 9…")
        let set = try await limactl(["shell", instance, "--", "sudo", "sh", "-c", Self.noSMEScript])
        guard set.status == 0 else {
            throw EngineError("Couldn’t turn SME off in the machine’s kernel: " + (set.output.split(separator: "\n").last.map(String.init) ?? ""))
        }
        try await stop()
        let again = try await limactl(Self.startArguments(instance: instance, creating: false, resources: EngineResources(cpus: 0, memoryGiB: 0, diskGiB: 0))) { line in progress(Self.plain(line)) }
        guard again.status == 0 else { throw EngineError("Lima couldn’t start the machine again.") }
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
