import BuiltinTools
import CryptoKit
import Foundation
import Store

/// Apple's containers on this Mac, through its `container` command (github.com/apple/container): each container a
/// lightweight Linux VM of its own, from OCI images. Whether it is installed and its services run.
public enum AppleContainers {
    public enum Status: Equatable, Sendable {
        /// No `container` command.
        case notInstalled
        /// `container` is there, but its services don't run (`container system start`).
        case stopped(detail: String)
        case running
    }

    /// The `container` command, where Apple's installer puts it.
    public static var executable: String? {
        ["/usr/local/bin/container", "/opt/homebrew/bin/container"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func status() async -> Status {
        guard executable != nil else { return .notInstalled }
        do {
            let result = try await run(["system", "status"], timeout: .seconds(15))
            return result.status == 0 ? .running : .stopped(detail: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return .stopped(detail: error.localizedDescription)
        }
    }

    /// Starts the services; the first time `container` also fetches the Linux kernel its VMs boot — unless
    /// `installingKernel` is false, as when AI Studio opens: nothing large is fetched unasked.
    public static func startSystem(installingKernel: Bool = true) async throws {
        try await checked(["system", "start", installingKernel ? "--enable-kernel-install" : "--disable-kernel-install"], timeout: .seconds(600))
    }

    /// Stops the services, and with them every container.
    public static func stopSystem(timeout: Duration = .seconds(30)) async throws {
        try await checked(["system", "stop"], timeout: timeout)
    }

    /// Runs `container` with the tools' folders on its PATH.
    package static func run(_ arguments: [String], timeout: Duration = .seconds(120), input: Data? = nil, limit: Int = 50_000) async throws -> ProcessOutput {
        guard let executable else { throw Failure(output: notInstalled) }
        return try await ProcessRunner.run(executable, arguments, environment: ["PATH": ProcessRunner.toolPath], timeout: timeout, limit: limit, input: input)
    }

    @discardableResult
    package static func checked(_ arguments: [String], timeout: Duration = .seconds(120), input: Data? = nil) async throws -> String {
        let result = try await run(arguments, timeout: timeout, input: input)
        guard result.status == 0, !result.timedOut else { throw Failure(output: result.output) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var notInstalled: String { String(localized: "Apple’s container tool isn’t installed on this Mac.") }

    public struct Failure: LocalizedError {
        public let output: String
        public var errorDescription: String? {
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? String(localized: "container failed.") : text
        }
    }

    /// The containers `container ls --all --format json` lists, by name, with their state; read leniently.
    package static func states(inList data: Data) -> [String: String] {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [:] }
        var states: [String: String] = [:]
        for entry in list {
            let configuration = entry["configuration"] as? [String: Any]
            guard let name = (configuration?["id"] ?? entry["id"] ?? entry["name"]) as? String else { continue }
            // 1.7 gives `"status": {"state": "running", "networks": …}`; a plain string is read too.
            let status = entry["status"] ?? entry["state"]
            states[name] = ((status as? [String: Any])?["state"] as? String ?? status as? String ?? "").lowercased()
        }
        return states
    }
}

/// The image a project's container is made from when it names none: Debian with git and the shell's usual tools,
/// a user `agent` who may use sudo, and AI Studio's kits for the project's languages — the sbx kits' Dockerfiles,
/// joined into one: their stages renamed after the kit, a kit made `FROM scratch` copied over the image, one made
/// from Debian built on top of it.
public enum ContainerImage {
    static let base = """
    FROM debian:trixie-slim AS ai-studio-base
    RUN apt-get update \\
        && apt-get install -y --no-install-recommends bash ca-certificates curl git less openssh-client procps python3 sudo unzip xz-utils zip \\
        && rm -rf /var/lib/apt/lists/* \\
        && useradd -m -s /bin/bash -u 1000 agent \\
        && echo 'agent ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/agent && chmod 440 /etc/sudoers.d/agent
    """

    /// Docker for a project that builds and runs images: docker:dind's static programs — the engine, its CLI with
    /// compose and buildx — over the image, with iptables for its networks and a script that starts the engine when
    /// the container does (see `ContainerDocker`).
    static let dockerStage = "FROM docker.io/library/docker:dind AS ai-studio-docker"
    static let dockerLayer = #"""
    COPY --from=ai-studio-docker /usr/local/bin/docker /usr/local/bin/dockerd /usr/local/bin/docker-proxy /usr/local/bin/docker-init /usr/local/bin/runc /usr/local/bin/containerd-shim-runc-v2 /usr/local/bin/ctr /usr/local/bin/
    COPY --from=ai-studio-docker /usr/local/libexec/docker/cli-plugins/ /usr/local/libexec/docker/cli-plugins/
    RUN apt-get update \
        && apt-get install -y --no-install-recommends iptables \
        && rm -rf /var/lib/apt/lists/* \
        && groupadd -f docker && usermod -aG docker agent
    COPY --chmod=755 <<'EOF' /usr/local/bin/ai-studio-docker
    #!/bin/sh
    # Starts Docker in AI Studio's Apple container, whose kernel is the container's own: /proc/sys made writable
    # for Docker's networks, binfmt_misc shown (Rosetta's handler runs x86-64 images), dockerd started once.
    docker info >/dev/null 2>&1 && exit 0
    mount -o remount,rw /proc/sys 2>/dev/null
    [ -e /proc/sys/fs/binfmt_misc/register ] || mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null
    setsid dockerd >/var/log/dockerd.log 2>&1 </dev/null &
    i=0
    while [ $i -lt 120 ]; do
        if docker info >/dev/null 2>&1; then chmod 666 /var/run/docker.sock; exit 0; fi
        sleep 0.5; i=$((i + 1))
    done
    exit 1
    EOF
    """#

    /// The whole Dockerfile for these kits; `docker`: with Docker in it.
    public static func dockerfile(kits: [SandboxKits.Kit], docker: Bool = false) -> String {
        var globals: [String] = []
        var stages: [String] = [base] + (docker ? [dockerStage] : [])
        var current = "ai-studio-base"
        var copies: [String] = []
        for kit in kits {
            guard let text = SandboxKits.files[kit.name]?["\(kit.name).dockerfile"] else { continue }
            let joined = join(text, kit: kit.name, onto: current)
            globals += joined.globals.filter { !globals.contains($0) }
            stages.append(joined.text)
            if joined.isLayer {
                copies.append("COPY --from=\(kit.name)-out / /")
                copies += joined.environment
            } else {
                current = "\(kit.name)-out"
            }
        }
        let final = (["FROM \(current) AS ai-studio"] + copies + (docker ? [dockerLayer] : []) + [
            "RUN git config --system --add safe.directory '*'",
            "USER agent",
            "WORKDIR /home/agent",
            // The proxy of AI Studio's gateway kept for the engine, which pulls through it.
            docker ? "CMD [\"sh\", \"-c\", \"sudo -E /usr/local/bin/ai-studio-docker; exec sleep infinity\"]" : "CMD [\"sleep\", \"infinity\"]",
        ]).joined(separator: "\n")
        return (["# syntax=docker/dockerfile:1"] + globals + stages + [final]).joined(separator: "\n\n") + "\n"
    }

    /// The tag of the image for these kits: it changes with the Dockerfile, so a changed kit builds anew.
    public static func tag(kits: [SandboxKits.Kit], docker: Bool = false) -> String {
        let digest = SHA256.hash(data: Data(dockerfile(kits: kits, docker: docker).utf8)).map { String(format: "%02x", $0) }.joined()
        return "ai-studio-sandbox:\(digest.prefix(12))"
    }

    struct Joined {
        var globals: [String] = []
        var text = ""
        /// Its last stage is `FROM scratch`: files to copy over the image.
        var isLayer = false
        /// That stage's `ENV`, which copying its files doesn't carry.
        var environment: [String] = []
    }

    /// One kit's Dockerfile, its stages prefixed with the kit's name; its last stage is `<kit>-out`.
    static func join(_ dockerfile: String, kit: String, onto image: String) -> Joined {
        // Instructions over several lines are kept together.
        var instructions: [String] = []
        var pending = ""
        for line in dockerfile.components(separatedBy: "\n") {
            if pending.isEmpty, line.trimmingCharacters(in: .whitespaces).hasPrefix("#") || line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            pending += pending.isEmpty ? line : "\n" + line
            // A heredoc runs to its closing word.
            if let word = heredoc(in: pending), !pending.components(separatedBy: "\n").dropFirst().contains(word) { continue }
            if line.hasSuffix("\\") { continue }
            instructions.append(pending)
            pending = ""
        }
        if !pending.isEmpty { instructions.append(pending) }

        let froms = instructions.indices.filter { instructions[$0].uppercased().hasPrefix("FROM ") }
        guard let last = froms.last else { return Joined() }
        var names: [String] = []
        for index in froms {
            let words = instructions[index].split(separator: " ").map(String.init)
            if let at = words.firstIndex(where: { $0.uppercased() == "AS" }), at + 1 < words.count { names.append(words[at + 1]) }
        }
        func renamed(_ text: String) -> String {
            var text = text
            for name in names.sorted(by: { $0.count > $1.count }) {
                text = text.replacingOccurrences(of: "--from=\(name) ", with: "--from=\(kit)-\(name) ")
                text = text.replacingOccurrences(of: "--from=\(name)\n", with: "--from=\(kit)-\(name)\n")
            }
            return text
        }
        var joined = Joined()
        var lines: [String] = []
        for (index, instruction) in instructions.enumerated() {
            if index < froms[0] {
                joined.globals.append(instruction)
                continue
            }
            guard froms.contains(index) else {
                lines.append(renamed(instruction))
                if index > last, instruction.uppercased().hasPrefix("ENV ") { joined.environment.append(instruction) }
                continue
            }
            var words = instruction.split(separator: " ").map(String.init)
            var name: String?
            if let at = words.firstIndex(where: { $0.uppercased() == "AS" }) {
                name = at + 1 < words.count ? words[at + 1] : nil
                words.removeSubrange(at...)
            }
            // `FROM <stage>` names a stage of this kit, perhaps through an ARG (`server-${TARGETARCH}`).
            if words.count > 1 {
                let source = words[1]
                let stem = source.prefix { $0 != "$" }
                if names.contains(where: { $0 == source || (source.contains("$") && !stem.isEmpty && $0.hasPrefix(stem)) }) {
                    words[1] = "\(kit)-\(source)"
                }
            }
            if index == last {
                if words.count > 1, words[1] == "scratch" {
                    joined.isLayer = true
                } else if words.count > 1 {
                    // A kit made from Debian: built on the image so far, whose Debian it is.
                    words[1] = image
                }
                lines.append(words.joined(separator: " ") + " AS \(kit)-out")
            } else {
                lines.append(words.joined(separator: " ") + (name.map { " AS \(kit)-\($0)" } ?? ""))
            }
        }
        joined.text = lines.joined(separator: "\n")
        return joined
    }

    /// The closing word of a heredoc the instruction opens (`<<'SCRIPT'`, `<<EOF`), if any.
    private static func heredoc(in instruction: String) -> String? {
        guard let first = instruction.components(separatedBy: "\n").first, let range = first.range(of: "<<") else { return nil }
        let word = first[range.upperBound...].prefix { !$0.isWhitespace }.trimmingCharacters(in: CharacterSet(charactersIn: "-'\""))
        return word.isEmpty ? nil : word
    }
}

/// A project's Apple container: a VM named as its sandbox would be, from the project's image or one AI Studio
/// builds. Each git repository is a private clone inside, at the path it has on the Mac, made from the Mac's copy
/// mounted read-only; a folder that isn't a repository is mounted as it is. Commits come back as a git bundle.
public struct ProjectContainer: Sendable {
    public enum State: Equatable, Sendable {
        case notCreated
        case running
        case stopped
        case other(String)
    }

    public let project: Project

    public init(project: Project) {
        self.project = project
    }

    public var name: String { ProjectSandbox.name(projectName: project.name, id: project.id) }

    /// The image the project names; empty for AI Studio's own.
    public var image: String {
        if case .container(let image) = project.environment { return image.trimmingCharacters(in: .whitespaces) }
        return ""
    }

    public var hostFolders: [URL] { ProjectSandbox(project: project).hostFolders }

    /// Where the Mac's copy of the `index`th repository is mounted.
    static func origin(_ index: Int) -> String { "/ai-studio/origin/\(index)" }

    public func state() async throws -> State {
        let output = try await AppleContainers.checked(["ls", "--all", "--format", "json"], timeout: .seconds(20))
        return Self.state(of: name, inList: Data(output.utf8))
    }

    package static func state(of name: String, inList data: Data) -> State {
        guard let status = AppleContainers.states(inList: data)[name] else { return .notCreated }
        switch status {
        case "running": return .running
        case "stopped", "exited", "created": return .stopped
        default: return .other(status)
        }
    }

    /// The arguments of `container run` that make it.
    /// `gateway`: the address and port of AI Studio's gateway on its network, which the container joins.
    /// `docker`: with Docker inside, which needs every capability in the container's own kernel, and Rosetta, when
    /// `rosetta`, for images of x86-64.
    package func runArguments(image: String, folders: [(URL, isRepository: Bool)], defaults: SandboxDefaults = .current,
                              gateway: (address: String, port: UInt16)? = nil, docker: Bool = false, rosetta: Bool = ContainerDocker.hasRosetta) -> [String] {
        var arguments = ["run", "--detach", "--name", name] + defaults.containerArguments
        if docker { arguments += ["--cap-add", "ALL"] + (rosetta ? ["--rosetta"] : []) }
        if let gateway {
            arguments += ["--network", ContainerNetworking.networkName]
            arguments += ContainerNetworking.proxyEnvironment(gateway: gateway.address, port: gateway.port).flatMap { ["--env", $0] }
        }
        for (index, folder) in folders.enumerated() {
            let path = folder.0.path(percentEncoded: false).trimmingSuffix("/")
            let target = folder.isRepository ? Self.origin(index) : path
            arguments += ["--mount", "type=bind,source=\(path),target=\(target)" + (folder.isRepository ? ",readonly" : "")]
        }
        // An image of the user's own may have no command that keeps running.
        return arguments + (self.image.isEmpty ? [image] : ["--entrypoint", "sleep", image, "infinity"])
    }

    /// The script that clones the mounted repositories inside, each at its Mac path, keeping the Mac's `origin`.
    package static func cloneScript(_ clones: [(index: Int, path: String, origin: String?)]) -> String {
        clones.map { clone in
            let path = Shell.quote(clone.path)
            var steps = [
                "sudo mkdir -p \(path)",
                "sudo chown \"$(id -u):$(id -g)\" \(path)",
                "git clone -q \(origin(clone.index)) \(path)",
            ]
            if let url = clone.origin { steps.append("git -C \(path) remote set-url origin \(Shell.quote(url))") }
            return steps.joined(separator: " && ")
        }.joined(separator: " && ")
    }

    /// Makes the container. Repositories from git URLs are first cloned on this Mac, as for a sandbox; AI Studio's
    /// image is built the first time its kits are asked for.
    public func create(progress: @Sendable (String) -> Void = { _ in }) async throws {
        let folders = hostFolders
        for (repository, folder) in zip(project.repositories, folders) {
            if case .repository(let url) = repository.source, !FileManager.default.fileExists(atPath: folder.path) {
                progress(String(localized: "Cloning \(repository.name)…"))
                try await GitClone.clone(url, into: folder)
            }
        }
        guard !folders.isEmpty else { throw AppleContainers.Failure(output: String(localized: "The project has no repository.")) }
        var image = self.image
        // Docker inside for a project with Dockerfiles or compose files, in AI Studio's image.
        let docker = image.isEmpty && SandboxDefaults.usesDocker(folders)
        if image.isEmpty {
            let kits = SandboxKits.needed(in: folders)
            image = ContainerImage.tag(kits: kits, docker: docker)
            let exists = try await AppleContainers.run(["image", "inspect", image], timeout: .seconds(30)).status == 0
            if !exists {
                let parts = kits.map(\.title) + (docker ? ["Docker"] : [])
                progress(parts.isEmpty ? String(localized: "Building the container’s image… The first time takes a while.")
                         : String(localized: "Building the container’s image with \(parts.formatted(.list(type: .and)))… The first time takes a while."))
                let context = FileManager.default.temporaryDirectory.appending(path: "ai-studio-image-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: context) }
                try ContainerImage.dockerfile(kits: kits, docker: docker).write(to: context.appending(path: "Dockerfile"), atomically: true, encoding: .utf8)
                try await AppleContainers.checked(["build", "--progress", "plain", "--tag", image, "--file", context.appending(path: "Dockerfile").path(percentEncoded: false),
                                                   context.path(percentEncoded: false)], timeout: .seconds(3600))
            }
        }
        let repositories = folders.map { (folder: URL) -> (URL, isRepository: Bool) in
            (folder, FileManager.default.fileExists(atPath: folder.appending(path: ".git").path(percentEncoded: false)))
        }
        var gateway: (address: String, port: UInt16)?
        if SandboxDefaults.current.containerNetwork == .gateway {
            progress(String(localized: "Preparing the gateway…"))
            let network = try await ContainerNetworking.ensureNetwork()
            gateway = (network.gateway, try await ContainerNetworking.prepareGateway())
        }
        progress(String(localized: "Starting the container…"))
        try await AppleContainers.checked(runArguments(image: image, folders: repositories, gateway: gateway, docker: docker), timeout: .seconds(600))
        if gateway != nil {
            _ = try? await ContainerHost(name: name).run(ContainerNetworking.sudoKeepsProxy, in: "/", timeout: .seconds(60))
        }
        var clones: [(index: Int, path: String, origin: String?)] = []
        for (index, folder) in repositories.enumerated() where folder.isRepository {
            let path = folder.0.path(percentEncoded: false).trimmingSuffix("/")
            let origin = try? await ProcessRunner.run("/usr/bin/git", ["-C", path, "remote", "get-url", "origin"], timeout: .seconds(10))
            let url = origin.flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            clones.append((index, path, url.flatMap { $0.isEmpty ? nil : $0 }))
        }
        guard !clones.isEmpty else { return }
        progress(String(localized: "Cloning the repositories into the container…"))
        let result = try await ContainerHost(name: name).run(Self.cloneScript(clones), in: "/", timeout: .seconds(600))
        guard result.status == 0 else { throw AppleContainers.Failure(output: result.output) }
        await WorkspaceSettings.bring(clones.map(\.path), to: ContainerHost(name: name))
    }

    public func start() async throws {
        // Its way out, if it was made with the gateway.
        _ = try? await ContainerNetworking.prepareGateway()
        try await AppleContainers.checked(["start", name], timeout: .seconds(120))
    }

    public func stop() async throws {
        try await AppleContainers.checked(["stop", name], timeout: .seconds(60))
    }

    /// Removes the container with what's inside it; the project's folders on this Mac are untouched.
    public func remove() async throws {
        try await AppleContainers.checked(["delete", "--force", name], timeout: .seconds(120))
    }

    /// The commits of `branch` in the clone at `repository`, as a git bundle on this Mac to fetch from; the
    /// caller removes it.
    public func bundle(_ branch: String, in repository: String) async throws -> URL {
        let inside = "/tmp/ai-studio-\(UUID().uuidString.prefix(8)).bundle"
        let host = ContainerHost(name: name)
        let made = try await host.run("git bundle create -q \(Shell.quote(inside)) \(Shell.quote("refs/heads/\(branch)"))", in: repository, timeout: .seconds(180))
        guard made.status == 0 else { throw AppleContainers.Failure(output: made.output) }
        let local = FileManager.default.temporaryDirectory.appending(path: (inside as NSString).lastPathComponent)
        defer { Task { _ = try? await host.run("rm -f \(Shell.quote(inside))", in: "/", timeout: .seconds(30)) } }
        try await AppleContainers.checked(["cp", "\(name):\(inside)", local.path(percentEncoded: false)], timeout: .seconds(180))
        return local
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

// MARK: Host

/// A project's Apple container: commands and files through `container exec`, which needs it running, so a stopped
/// one is started first.
public struct ContainerHost: ProjectHost {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    public var identity: String { "container:\(name)" }

    func arguments(for command: String, interactive: Bool = false) -> [String] {
        ["exec"] + (interactive ? ["--interactive"] : []) + [name, "sh", "-lc", Shell.toolPath + command]
    }

    /// Runs `container exec`, starting the container when it isn't running.
    private func exec(_ command: String, interactive: Bool = false, timeout: Duration, limit: Int = 50_000, input: Data? = nil) async throws -> ProcessOutput {
        let result = try await AppleContainers.run(arguments(for: command, interactive: interactive), timeout: timeout, input: input, limit: limit)
        guard result.status != 0, Self.isStopped(result.output) else { return result }
        try await AppleContainers.checked(["start", name], timeout: .seconds(120))
        return try await AppleContainers.run(arguments(for: command, interactive: interactive), timeout: timeout, input: input, limit: limit)
    }

    /// What `container exec` says of a container that isn't running.
    static func isStopped(_ output: String) -> Bool {
        let text = output.lowercased()
        return text.contains("not running") || text.contains("is stopped") || text.contains("invalidstate")
    }

    public func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        let result = try await exec("cd \(Shell.quote(folder)) && \(command)", timeout: timeout)
        return CommandOutput(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    public func read(_ path: String) async throws -> Data {
        let result = try await exec("base64 < \(Shell.quote(path))", timeout: .seconds(120), limit: 50_000_000)
        let encoded = result.output.split(whereSeparator: \.isNewline).filter { line in
            line.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") }
        }.joined()
        guard result.status == 0, let data = Data(base64Encoded: encoded) else {
            throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    public func write(_ data: Data, to path: String) async throws {
        let folder = (path as NSString).deletingLastPathComponent
        let command = "mkdir -p \(Shell.quote(folder)) && base64 -d > \(Shell.quote(path))"
        let result = try await exec(command, interactive: true, timeout: .seconds(300),
                                    input: data.base64EncodedData(options: [.lineLength76Characters, .endLineWithLineFeed]))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func list(_ folder: String) async throws -> [String] {
        let result = try await exec(Shell.listing(folder), timeout: .seconds(60))
        guard result.status == 0 else { throw HostFailure(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Shell.parseListing(result.output)
    }

    public func start(_ script: String, in folder: String) -> RunningCommand {
        guard let executable = AppleContainers.executable else { return RunningCommand(failure: AppleContainers.notInstalled) }
        // As in a sandbox: ending `exec` may leave the command running inside, so Stop signals its process group.
        let pidFile = "/tmp/ais-run-\(UUID().uuidString.prefix(12)).pid"
        let name = name
        return RunningCommand(
            executable: executable,
            arguments: arguments(for: "export PYTHONUNBUFFERED=1; echo $$ > \(pidFile) && cd \(Shell.quote(folder)) && \(script)", interactive: true),
            environment: ["PATH": ProcessRunner.toolPath],
            remoteStop: {
                let kill = "p=$(cat \(pidFile) 2>/dev/null) && { kill -TERM -- -$p 2>/dev/null || kill -TERM $p; sleep 2; kill -KILL -- -$p 2>/dev/null; }; rm -f \(pidFile)"
                _ = try? await AppleContainers.run(["exec", name, "sh", "-c", kill], timeout: .seconds(30))
            }
        )
    }

    public func launch(_ command: String, in folder: String) -> ProcessLaunch {
        ProcessLaunch(
            executable: AppleContainers.executable ?? "container",
            arguments: arguments(for: "cd \(Shell.quote(folder)) && exec \(command)", interactive: true),
            environment: ["PATH": ProcessRunner.toolPath]
        )
    }

    /// Through a relay inside the container.
    public func tunnel(to address: String, port: Int) -> ProcessLaunch? {
        launch(Relay.command(address: address, port: port), in: "/")
    }
}
