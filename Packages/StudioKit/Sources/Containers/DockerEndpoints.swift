import Foundation

/// A Docker Engine on this Mac that AI Studio can talk to: its own, or one of Colima, Docker Desktop, OrbStack,
/// Rancher Desktop, Podman — whatever `docker` contexts or the usual sockets show.
public struct DockerEndpoint: Identifiable, Hashable, Sendable {
    /// The socket's path, which tells two engines apart.
    public var id: String { socket.path(percentEncoded: false) }
    public let name: String
    public let socket: URL
    /// Whether `docker` in Terminal goes to it.
    public var isCurrent = false
    /// AI Studio's own engine, which it starts and stops.
    public var isStudio = false
    /// AI Studio's x86_64 machine, emulated by QEMU (one of its own engines too).
    public var isIntel = false

    public init(name: String, socket: URL, isCurrent: Bool = false, isStudio: Bool = false, isIntel: Bool = false) {
        self.name = name
        self.socket = socket
        self.isCurrent = isCurrent
        self.isStudio = isStudio
        self.isIntel = isIntel
    }
}

public enum DockerEndpoints {
    /// The sockets engines leave where they usually do, by the engine's name.
    public static func knownSockets(home: URL = .homeDirectory) -> [(name: String, socket: URL)] {
        [
            ("Colima", home.appending(path: ".colima/default/docker.sock")),
            ("Docker Desktop", home.appending(path: ".docker/run/docker.sock")),
            ("OrbStack", home.appending(path: ".orbstack/run/docker.sock")),
            ("Rancher Desktop", home.appending(path: ".rd/docker.sock")),
            ("Docker", URL(filePath: "/var/run/docker.sock")),
        ]
    }

    /// The contexts in `docker context ls --format '{{json .}}'`: each one's name, its unix socket and whether it
    /// is the current one; contexts on TCP or SSH are left out.
    public static func contexts(_ output: String) -> [(name: String, socket: URL, current: Bool)] {
        output.split(separator: "\n").compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let name = object["Name"] as? String,
                  let endpoint = object["DockerEndpoint"] as? String, endpoint.hasPrefix("unix://") else { return nil }
            let current = (object["Current"] as? Bool) ?? ((object["Current"] as? String) == "true")
            return (name, URL(filePath: String(endpoint.dropFirst("unix://".count))), current)
        }
    }

    /// The engines to choose from: the current context's first, then the others whose sockets are there, AI
    /// Studio's own last; each socket once, under the friendliest name it has.
    public static func found(contexts: String?, studio: URL, intel: URL? = nil, home: URL = .homeDirectory,
                             exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) -> [DockerEndpoint] {
        let studioPath = studio.standardizedFileURL.path(percentEncoded: false)
        let known = knownSockets(home: home)
        func friendly(_ socket: URL, _ fallback: String) -> String {
            let path = socket.standardizedFileURL.path(percentEncoded: false)
            if path == studioPath { return "AI Studio" }
            if path.contains("/.colima/") {
                let profile = socket.deletingLastPathComponent().lastPathComponent
                return profile == "default" ? "Colima" : "Colima (\(profile))"
            }
            return known.first { $0.socket.standardizedFileURL.path(percentEncoded: false) == path }?.name ?? fallback
        }
        var result: [DockerEndpoint] = []
        func add(_ endpoint: DockerEndpoint) {
            if let index = result.firstIndex(where: { $0.id == endpoint.id }) {
                if endpoint.isCurrent { result[index].isCurrent = true }
            } else {
                result.append(endpoint)
            }
        }
        for context in self.contexts(contexts ?? "") where exists(context.socket) || context.socket.standardizedFileURL.path(percentEncoded: false) == studioPath {
            add(DockerEndpoint(name: friendly(context.socket, context.name), socket: context.socket.standardizedFileURL, isCurrent: context.current,
                               isStudio: context.socket.standardizedFileURL.path(percentEncoded: false) == studioPath))
        }
        for socket in known where exists(socket.socket) {
            add(DockerEndpoint(name: friendly(socket.socket, socket.name), socket: socket.socket.standardizedFileURL))
        }
        add(DockerEndpoint(name: "AI Studio", socket: studio.standardizedFileURL, isStudio: true))
        if let intel { add(DockerEndpoint(name: "AI Studio · x86_64", socket: intel.standardizedFileURL, isStudio: true, isIntel: true)) }
        let ordered = result.filter(\.isCurrent) + result.filter { !$0.isCurrent && !$0.isStudio } + result.filter { !$0.isCurrent && $0.isStudio }
        return ordered
    }
}
