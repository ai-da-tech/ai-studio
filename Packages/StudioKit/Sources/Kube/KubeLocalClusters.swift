import Databases
import Foundation
import MCPKit
import Updates

/// Kubernetes on this Mac, as the user's kuberneties extension makes it: kind and k3d in Docker containers,
/// minikube with Docker as its driver — on whichever Docker Engine the user picks (AI Studio's own, Colima, Docker
/// Desktop…). The programs come from the Mac's PATH or, when it hasn't got them, from their makers' GitHub releases
/// into AI Studio's folder. A new cluster's kubeconfig is written to a file of its own and merged into the user's by
/// `KubeConfigImport`, so names already there aren't overwritten and a copy is kept.
public enum KubeLocalClusters {
    public enum Engine: String, Sendable, CaseIterable, Identifiable {
        case kind, k3d, minikube

        public var id: String { rawValue }

        public var title: String { rawValue }

        public var detail: String {
            switch self {
            case .kind: String(localized: "Upstream Kubernetes in Docker containers, closest to a real cluster.")
            case .k3d: String(localized: "Lightweight k3s in Docker: starts in seconds and uses little memory.")
            case .minikube: String(localized: "Kubernetes in a Docker container, with many built-in add-ons.")
            }
        }

        /// The context the program names for a cluster.
        public func context(_ name: String) -> String {
            switch self {
            case .kind: "kind-\(name)"
            case .k3d: "k3d-\(name)"
            case .minikube: name
            }
        }

        /// kind and minikube drive the docker command; k3d speaks to the engine itself.
        public var needsDockerCommand: Bool { self != .k3d }

        /// About how much the program is, in megabytes.
        public var approximateMegabytes: Int {
            switch self {
            case .kind: 10
            case .k3d: 24
            case .minikube: 140
            }
        }

        public var release: ReleaseTool {
            switch self {
            case .kind: ReleaseTool(repository: "kubernetes-sigs/kind", command: "kind", folder: "tools/kind") { _ in "kind-darwin-arm64" }
            case .k3d: ReleaseTool(repository: "k3d-io/k3d", command: "k3d", folder: "tools/k3d") { _ in "k3d-darwin-arm64" }
            case .minikube: ReleaseTool(repository: "kubernetes/minikube", command: "minikube", folder: "tools/minikube") { _ in "minikube-darwin-arm64" }
            }
        }

        /// The program: on the PATH AI Studio's tools use, else the one AI Studio downloaded.
        public func program() -> URL? {
            KubeLocalClusters.onPath(rawValue) ?? release.installed()?.executable
        }
    }

    /// What a new cluster is to be.
    public struct Options: Sendable, Equatable {
        public var engine: Engine
        public var name: String
        public var workers: Int
        /// `v1.31.0`; empty for the program's own default.
        public var version: String
        /// Ports 80 and 443 of the Mac lead to the cluster, for an ingress controller.
        public var ingressPorts: Bool

        public init(engine: Engine, name: String, workers: Int = 0, version: String = "", ingressPorts: Bool = false) {
            self.engine = engine
            self.name = name
            self.workers = workers
            self.version = version
            self.ingressPorts = ingressPorts
        }

        /// The version with its `v`, or nil for the default.
        var taggedVersion: String? {
            let trimmed = version.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.hasPrefix("v") ? trimmed : "v\(trimmed)"
        }
    }

    /// A cluster one of the programs knows about.
    public struct Cluster: Sendable, Hashable, Identifiable {
        public let engine: Engine
        public let name: String
        /// "running", "stopped"; nil when the program doesn't say.
        public let status: String?

        public var id: String { "\(engine.rawValue)/\(name)" }
        public var context: String { engine.context(name) }

        public init(engine: Engine, name: String, status: String? = nil) {
            self.engine = engine
            self.name = name
            self.status = status
        }
    }

    // MARK: Names and versions

    /// Why `name` can't be a cluster's name, or nil when it can: it becomes part of Docker containers' names.
    public static func problem(withName name: String) -> String? {
        if name.isEmpty { return String(localized: "Name the cluster.") }
        let allowed = name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        if !allowed || name.hasPrefix("-") || name.hasSuffix("-") {
            return String(localized: "Use lowercase letters, digits and “-”, not at either end.")
        }
        if name.count > 32 { return String(localized: "Use at most 32 characters.") }
        return nil
    }

    /// Whether `version` is empty or reads as a Kubernetes version, `v1.31.0` or `1.31.0`.
    public static func isVersion(_ version: String) -> Bool {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        let parts = (trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed).split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    // MARK: Command lines

    /// kind's cluster configuration: the control plane (with ports 80 and 443 and the label ingress-nginx's kind
    /// setup schedules on, when asked) and the workers, each on the version's node image.
    public static func kindConfig(_ options: Options) -> String {
        let image = options.taggedVersion.map { "kindest/node:\($0)" }
        var lines = ["kind: Cluster", "apiVersion: kind.x-k8s.io/v1alpha4", "name: \(options.name)", "nodes:", "- role: control-plane"]
        if let image { lines.append("  image: \(image)") }
        if options.ingressPorts {
            lines += ["  kubeadmConfigPatches:", "  - |", "    kind: InitConfiguration", "    nodeRegistration:", "      kubeletExtraArgs:",
                      "        node-labels: \"ingress-ready=true\"", "  extraPortMappings:"]
            for port in [80, 443] {
                lines += ["  - containerPort: \(port)", "    hostPort: \(port)", "    protocol: TCP"]
            }
        }
        for _ in 0..<max(0, options.workers) {
            lines.append("- role: worker")
            if let image { lines.append("  image: \(image)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func kindCreateArguments(_ options: Options, config: String, kubeconfig: String) -> [String] {
        ["create", "cluster", "--name", options.name, "--config", config, "--kubeconfig", kubeconfig, "--wait", "180s"]
    }

    /// k3d leaves the Mac's kubeconfig alone; its own is read with `k3d kubeconfig get` after.
    public static func k3dCreateArguments(_ options: Options) -> [String] {
        var arguments = ["cluster", "create", options.name, "--agents", String(max(0, options.workers)),
                         "--kubeconfig-update-default=false", "--kubeconfig-switch-context=false", "--wait"]
        if let version = options.taggedVersion {
            arguments += ["--image", "rancher/k3s:\(version.contains("k3s") ? version : "\(version)-k3s1")"]
        }
        if options.ingressPorts {
            arguments += ["-p", "80:80@loadbalancer", "-p", "443:443@loadbalancer"]
        }
        return arguments
    }

    /// minikube on the docker driver; it writes its context to the kubeconfig `KUBECONFIG` names.
    public static func minikubeStartArguments(_ options: Options) -> [String] {
        var arguments = ["start", "--profile", options.name, "--driver", "docker", "--nodes", String(max(0, options.workers) + 1)]
        if let version = options.taggedVersion { arguments += ["--kubernetes-version", version] }
        if options.ingressPorts { arguments += ["--addons", "ingress", "--ports", "80:80,443:443"] }
        return arguments
    }

    public static func deleteArguments(_ cluster: Cluster, kubeconfig: String) -> [String] {
        switch cluster.engine {
        case .kind: ["delete", "cluster", "--name", cluster.name, "--kubeconfig", kubeconfig]
        case .k3d: ["cluster", "delete", cluster.name]
        case .minikube: ["delete", "--profile", cluster.name]
        }
    }

    public static func listArguments(_ engine: Engine) -> [String] {
        switch engine {
        case .kind: ["get", "clusters"]
        case .k3d: ["cluster", "list", "-o", "json"]
        case .minikube: ["profile", "list", "-o", "json"]
        }
    }

    // MARK: Lists

    /// `kind get clusters`: a name a line, or "No kind clusters found." (which kind writes to stderr anyway).
    public static func kindClusters(_ output: String) -> [Cluster] {
        output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("No kind clusters") && problem(withName: $0) == nil }
            .map { Cluster(engine: .kind, name: $0) }
    }

    /// `k3d cluster list -o json`: running while any of its servers is.
    public static func k3dClusters(_ output: String) -> [Cluster] {
        guard let list = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            let running = entry["serversRunning"] as? Int
            return Cluster(engine: .k3d, name: name, status: running.map { $0 > 0 ? "running" : "stopped" })
        }
    }

    /// `minikube profile list -o json`: the valid profiles with their status.
    public static func minikubeClusters(_ output: String) -> [Cluster] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let valid = object["valid"] as? [[String: Any]] else { return [] }
        return valid.compactMap { profile in
            guard let name = profile["Name"] as? String else { return nil }
            return Cluster(engine: .minikube, name: name, status: (profile["Status"] as? String)?.lowercased())
        }
    }

    // MARK: Running

    /// Where the programs run: the Docker Engine's socket and the docker command beside the tools.
    public struct Setting: Sendable {
        /// The engine's socket; nil for docker's current context.
        public var docker: URL?
        /// Programs to use instead of the ones found, for tests.
        public var programs: [Engine: URL] = [:]

        public init(docker: URL?) { self.docker = docker }

        func program(_ engine: Engine) -> URL? { programs[engine] ?? engine.program() }

        func environment(kubeconfig: String?) -> [String: String] {
            var environment = ProcessInfo.processInfo.environment
            var path = MCPConnection.toolPath
            for engine in Engine.allCases {
                if let folder = program(engine)?.deletingLastPathComponent().path(percentEncoded: false), !path.contains(folder) { path += ":\(folder)" }
            }
            environment["PATH"] = path
            if let docker { environment["DOCKER_HOST"] = "unix://\(docker.path(percentEncoded: false))" }
            if let kubeconfig { environment["KUBECONFIG"] = kubeconfig }
            // kind and minikube print progress with colours and spinners unless told it isn't a terminal.
            environment["NO_COLOR"] = "1"
            environment["MINIKUBE_IN_STYLE"] = "false"
            return environment
        }
    }

    /// Makes the cluster and returns its kubeconfig, which the user's kubeconfig doesn't get yet; `line` hears
    /// what the program says as it works.
    public static func create(_ options: Options, setting: Setting, line: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let program = setting.program(options.engine) else { throw KubeConfig.Failure(message: String(localized: "\(options.engine.title) isn’t installed.")) }
        if options.engine.needsDockerCommand, onPath("docker") == nil {
            throw KubeConfig.Failure(message: String(localized: "\(options.engine.title) needs the docker command: brew install docker. k3d doesn’t."))
        }
        let fileManager = FileManager.default
        let work = fileManager.temporaryDirectory.appending(path: "ai-studio-cluster-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: work) }
        let kubeconfig = work.appending(path: "kubeconfig").path(percentEncoded: false)
        switch options.engine {
        case .kind:
            let config = work.appending(path: "kind.yaml")
            try Data(kindConfig(options).utf8).write(to: config)
            _ = try await run(program, kindCreateArguments(options, config: config.path(percentEncoded: false), kubeconfig: kubeconfig),
                              environment: setting.environment(kubeconfig: kubeconfig), line: line)
            return try String(contentsOfFile: kubeconfig, encoding: .utf8)
        case .k3d:
            _ = try await run(program, k3dCreateArguments(options), environment: setting.environment(kubeconfig: kubeconfig), line: line)
            return try await run(program, ["kubeconfig", "get", options.name], environment: setting.environment(kubeconfig: kubeconfig), line: nil)
        case .minikube:
            _ = try await run(program, minikubeStartArguments(options), environment: setting.environment(kubeconfig: kubeconfig), line: line)
            return try String(contentsOfFile: kubeconfig, encoding: .utf8)
        }
    }

    /// The clusters each installed program knows of, on the engine given.
    public static func list(setting: Setting) async -> [Cluster] {
        await withTaskGroup(of: [Cluster].self) { group in
            for engine in Engine.allCases {
                guard let program = setting.program(engine) else { continue }
                group.addTask {
                    guard let output = try? await run(program, listArguments(engine), environment: setting.environment(kubeconfig: nil), line: nil) else { return [] }
                    switch engine {
                    case .kind: return kindClusters(output)
                    case .k3d: return k3dClusters(output)
                    case .minikube: return minikubeClusters(output)
                    }
                }
            }
            var all: [Cluster] = []
            for await found in group { all += found }
            return all.sorted { ($0.engine.rawValue, $0.name) < ($1.engine.rawValue, $1.name) }
        }
    }

    /// Deletes the cluster and everything in it; the program takes its context out of `kubeconfig` itself, after
    /// a copy of the file is kept beside it.
    public static func delete(_ cluster: Cluster, kubeconfig: URL, setting: Setting, now: Date = .now) async throws {
        guard let program = setting.program(cluster.engine) else { throw KubeConfig.Failure(message: String(localized: "\(cluster.engine.title) isn’t installed.")) }
        let path = kubeconfig.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: path) { _ = try KubeConfigImport.backup(kubeconfig, now: now) }
        _ = try await run(program, deleteArguments(cluster, kubeconfig: path), environment: setting.environment(kubeconfig: path), line: nil)
    }

    /// The program on AI Studio's tools' PATH.
    static func onPath(_ command: String) -> URL? {
        MCPConnection.toolPath.split(separator: ":").map { URL(filePath: String($0)).appending(path: command) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }

    /// Runs a program, hearing its lines (both streams, colours taken out) as they come; its output when it ends
    /// well, else what it said last. Cancelling interrupts it.
    static func run(_ program: URL, _ arguments: [String], environment: [String: String],
                    line: (@Sendable (String) -> Void)?) async throws -> String {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let ended: @Sendable () async -> Int32
        do {
            ended = try ProcessExit.launch(process)
        } catch {
            throw KubeConfig.Failure(message: "\(program.lastPathComponent) couldn't start: \(error.localizedDescription)")
        }
        @Sendable func read(_ pipe: Pipe) -> Data {
            var all = Data()
            var pending = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                all.append(chunk)
                guard let line else { continue }
                pending.append(chunk)
                while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                    let text = plain(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...end)
                    if !text.isEmpty { line(text) }
                }
            }
            return all
        }
        return try await withTaskCancellationHandler {
            async let said = Task.detached { read(errors) }.value
            async let written = Task.detached { read(output) }.value
            let (complaint, data) = await (said, written)
            let status = await ended()
            if Task.isCancelled { throw CancellationError() }
            guard status == 0 else {
                let last = String(decoding: complaint, as: UTF8.self).split(whereSeparator: \.isNewline).map { plain(String($0)) }
                    .filter { !$0.isEmpty }.suffix(3).joined(separator: "\n")
                throw KubeConfig.Failure(message: last.isEmpty ? "\(program.lastPathComponent) failed (\(status))." : last)
            }
            return String(decoding: data, as: UTF8.self)
        } onCancel: { [running = Running(process)] in
            if running.process.isRunning { running.process.interrupt() }
        }
    }

    /// The process, for interrupting it from the cancellation handler.
    private final class Running: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    /// A line without terminal colours and the spaces around it.
    static func plain(_ text: String) -> String {
        text.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "").trimmingCharacters(in: .whitespaces)
    }
}
