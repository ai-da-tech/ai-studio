import CryptoKit
import Foundation

/// A Colima profile: its folder under Colima's home holds the socket of its Docker engine.
public struct ColimaTarget: Hashable, Sendable {
    /// Colima's home: `~/.colima`, or `COLIMA_HOME`.
    public let home: URL
    /// The profile's name, which is its folder's: `default`, or what `colima start --profile` takes.
    public let profile: String

    public init(home: URL, profile: String) {
        self.home = home
        self.profile = profile
    }

    public var folder: URL { home.appending(path: profile, directoryHint: .isDirectory) }
    public var socket: URL { folder.appending(path: "docker.sock") }
    public var socketPath: String { socket.path(percentEncoded: false) }
}

/// What a docker command will talk to.
public enum DockerEngine: Equatable, Sendable {
    /// A Colima profile's socket.
    case colima(ColimaTarget)
    /// Anything else: another socket, TCP, SSH.
    case other
    /// It can't be told from the script (a variable only the shell fills in, a context that isn't there, two
    /// options that contradict): nothing is done about it.
    case ambiguous
}

/// Which Docker engine a command reaches, by docker's own rules, from the options, the environment and its files:
/// `--context`, `-H`, `DOCKER_HOST`, `DOCKER_CONTEXT`, the current context in `config.json`, the default socket.
public enum DockerEndpointResolver {
    /// Where docker looks when nothing says otherwise.
    public static let defaultHost = "unix:///var/run/docker.sock"

    /// - Parameters:
    ///   - environment: This process's environment, which a run starts from.
    ///   - home: The user's home folder.
    public static func resolve(
        _ invocation: DockerInvocation,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = .homeDirectory
    ) -> DockerEngine {
        func variable(_ name: String) -> ScriptValue {
            if let set = invocation.environment[name] { return set }
            return .value(environment[name] ?? "")
        }
        func text(_ name: String) -> String? {
            guard case .value(let value) = variable(name), !value.isEmpty else { return nil }
            return value
        }
        for name in ["DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG", "COLIMA_HOME"] where variable(name) == .dynamic { return .ambiguous }
        let colimaHomes = colimaHomes(colima: text("COLIMA_HOME"), xdg: text("XDG_CONFIG_HOME"), home: home)

        func classify(_ host: String) -> DockerEngine {
            guard host.hasPrefix("unix://") else { return .other }
            let path = String(host.dropFirst("unix://".count))
            guard path.hasPrefix("/") else { return .other }
            return socket(path, in: colimaHomes)
        }
        func ofContext(_ name: String) -> DockerEngine {
            if name == "default" { return classify(text("DOCKER_HOST") ?? defaultHost) }
            let config = text("DOCKER_CONFIG").map { URL(filePath: $0, directoryHint: .isDirectory) } ?? home.appending(path: ".docker", directoryHint: .isDirectory)
            guard let host = contextHost(name, config: config) else { return .ambiguous }
            return classify(host)
        }

        // docker's own order: --context, -H, DOCKER_HOST, DOCKER_CONTEXT, the current context, the default.
        if let context = invocation.context {
            if invocation.host != nil { return .ambiguous }
            guard case .value(let name) = context, !name.isEmpty else { return .ambiguous }
            return ofContext(name)
        }
        if let host = invocation.host {
            guard case .value(let value) = host, !value.isEmpty else { return .ambiguous }
            return classify(value)
        }
        if let host = text("DOCKER_HOST") { return classify(host) }
        if let context = text("DOCKER_CONTEXT") { return ofContext(context) }
        let config = text("DOCKER_CONFIG").map { URL(filePath: $0, directoryHint: .isDirectory) } ?? home.appending(path: ".docker", directoryHint: .isDirectory)
        if let current = currentContext(config: config) { return ofContext(current) }
        return classify(defaultHost)
    }

    /// Colima's homes by its own rules: `COLIMA_HOME`; otherwise `~/.colima`, or `colima` in the config folder.
    static func colimaHomes(colima: String?, xdg: String?, home: URL) -> [URL] {
        if let colima { return [URL(filePath: colima, directoryHint: .isDirectory).standardizedFileURL] }
        let config = xdg.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? home.appending(path: ".config", directoryHint: .isDirectory)
        return [home.appending(path: ".colima", directoryHint: .isDirectory).standardizedFileURL,
                config.appending(path: "colima", directoryHint: .isDirectory).standardizedFileURL]
    }

    /// The Colima profile a socket path is of — `<home>/<profile>/docker.sock` — directly or as a link such as
    /// `/var/run/docker.sock → ~/.colima/default/docker.sock`; other sockets are `.other`.
    static func socket(_ path: String, in homes: [URL]) -> DockerEngine {
        var candidates = [path]
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            candidates.append(target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target)
        }
        for candidate in candidates {
            let url = URL(filePath: candidate).standardizedFileURL
            guard url.lastPathComponent == "docker.sock" else { continue }
            let folder = url.deletingLastPathComponent()
            let profile = folder.lastPathComponent
            for home in homes where folder.deletingLastPathComponent().path(percentEncoded: false) == home.path(percentEncoded: false) {
                // A name `colima start --profile` takes as one: not an option, not Lima's own `_lima`.
                guard let first = profile.first, first.isLetter || first.isNumber,
                      profile.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) else { continue }
                return .colima(ColimaTarget(home: home, profile: profile))
            }
        }
        return .other
    }

    /// `currentContext` of `config.json`.
    static func currentContext(config: URL) -> String? {
        guard let data = try? Data(contentsOf: config.appending(path: "config.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["currentContext"] as? String, !name.isEmpty else { return nil }
        return name
    }

    /// The host of a context's docker endpoint, from `contexts/meta/<sha256 of its name>/meta.json`.
    static func contextHost(_ name: String, config: URL) -> String? {
        let digest = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        let meta = config.appending(path: "contexts/meta/\(digest)/meta.json")
        guard let data = try? Data(contentsOf: meta),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let endpoints = object["Endpoints"] as? [String: Any],
              let docker = endpoints["docker"] as? [String: Any],
              let host = docker["Host"] as? String, !host.isEmpty else { return nil }
        return host
    }
}

/// The Colima profiles a run's commands need running.
public enum DockerAutostart {
    /// The profiles, each once, whose Docker engine a docker command of `steps` will talk to. Empty when no step
    /// runs docker, when the script starts Colima or switches context itself, or when an engine can't be told; a
    /// profile whose folder isn't there is left out too — starting it would create a machine, not wake one.
    ///
    /// Each step runs in a subshell of its own (`RunConfiguration.script`), so what one exports holds only for
    /// itself: each is read with its own environment alone.
    public static func targets(
        for steps: [RunConfiguration.Step],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = .homeDirectory
    ) -> [ColimaTarget] {
        var found: [ColimaTarget] = []
        var managed = false
        for step in steps {
            var exported: [String: ScriptValue] = [:]
            for (name, value) in step.environment where DockerScript.relevant.contains(name) { exported[name] = .configured(value) }
            let script = DockerScript.analyze(step.command, environment: exported)
            managed = managed || script.managesEngine
            for invocation in script.invocations where invocation.needsEngine {
                if case .colima(let target) = DockerEndpointResolver.resolve(invocation, environment: environment, home: home), !found.contains(target) {
                    found.append(target)
                }
            }
        }
        guard !managed else { return [] }
        return found.filter { var isFolder: ObjCBool = false; return FileManager.default.fileExists(atPath: $0.folder.path(percentEncoded: false), isDirectory: &isFolder) && isFolder.boolValue }
    }
}
