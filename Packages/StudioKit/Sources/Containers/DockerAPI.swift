import Foundation
import Synchronization
import AgentKit

/// An HTTP exchange with the Docker Engine: a request's method, path and body in, the status and body out.
public protocol DockerTransport: Sendable {
    func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data)
}

/// HTTP/1.1 over the engine's Unix socket, a connection per request.
public struct UnixSocketTransport: DockerTransport {
    public let socket: URL
    public let timeout: TimeInterval

    public init(socket: URL, timeout: TimeInterval = 60) {
        self.socket = socket
        self.timeout = timeout
    }

    public func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
        let socketPath = socket.path(percentEncoded: false)
        let timeout = timeout
        let active = Mutex<Int32?>(nil)
        let progress = path.hasPrefix("/images/create?") ? ToolProgress.report : nil
        let worker = Task.detached {
            var request = "\(method) \(path) HTTP/1.1\r\nHost: docker\r\nUser-Agent: AI-Studio\r\nConnection: close\r\n"
            if let body { request += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n" } else if method == "POST" { request += "Content-Length: 0\r\n" }
            var data = Data((request + "\r\n").utf8)
            if let body { data.append(body) }
            let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw EngineError("Couldn’t open a socket.") }
            active.withLock { $0 = descriptor }
            defer {
                active.withLock { $0 = nil }
                close(descriptor)
            }
            try Task.checkCancellation()
            let raw = try Self.exchange(data, at: socketPath, timeout: timeout, descriptor: descriptor, progress: progress)
            return try HTTPResponse.parse(raw)
        }
        return try await withTaskCancellationHandler {
            let result = await worker.result
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            worker.cancel()
            active.withLock { if let fd = $0 { shutdown(fd, SHUT_RDWR) } }
        }
    }

    private static func exchange(_ request: Data, at path: String, timeout: TimeInterval, descriptor: Int32,
                                 progress: (@Sendable (String) -> Void)?) throws -> Data {
        var seconds = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &seconds, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &seconds, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw EngineError("The socket’s path is too long.") }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw EngineError("The Docker Engine isn’t running.") }
        try Task.checkCancellation()
        try request.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                guard written > 0 else { throw EngineError("Couldn’t write to the Docker Engine.") }
                sent += written
            }
        }
        var response = Data()
        var pending = Data()
        var lastUpdate = ContinuousClock.now - .seconds(1)
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            try Task.checkCancellation()
            if count > 0 {
                response.append(contentsOf: chunk[..<count])
                if let progress {
                    pending.append(contentsOf: chunk[..<count])
                    while let end = pending.firstIndex(of: 10) {
                        let line = pending[..<end]
                        defer { pending.removeSubrange(...end) }
                        guard ContinuousClock.now - lastUpdate >= .milliseconds(250),
                              let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                              let status = event["status"] as? String else { continue }
                        progress([event["id"] as? String, status, event["progress"] as? String].compactMap { $0 }.joined(separator: " ") + "\n")
                        lastUpdate = .now
                    }
                }
            } else if count == 0 { break } else {
                throw errno == EAGAIN ? EngineError("The Docker Engine didn’t answer in time.", timedOut: true) : EngineError("Couldn’t read from the Docker Engine.")
            }
        }
        return response
    }
}

enum HTTPResponse {
    /// Status and body of a whole HTTP/1.1 response, a chunked body joined.
    static func parse(_ raw: Data) throws -> (status: Int, body: Data) {
        guard let end = raw.firstRange(of: Data("\r\n\r\n".utf8)) else { throw EngineError("The Docker Engine’s answer was cut short.") }
        let head = String(decoding: raw[raw.startIndex..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, let status = Int(parts[1]) else { throw EngineError("The Docker Engine’s answer has no status.") }
        let chunked = lines.dropFirst().contains { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }
        let body = Data(raw[end.upperBound...])
        return (status, chunked ? unchunk(body) : body)
    }

    static func unchunk(_ data: Data) -> Data {
        var result = Data()
        var index = data.startIndex
        while index < data.endIndex, let lineEnd = data[index...].firstRange(of: Data("\r\n".utf8)) {
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size > 0 else { break }
            let start = lineEnd.upperBound
            let stop = min(data.endIndex, start + size)
            result.append(data[start..<stop])
            index = min(data.endIndex, stop + 2)
        }
        return result
    }
}

/// A container as the engine lists it.
public struct DockerContainer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    /// running, exited, paused, created, restarting…
    public let state: String
    /// "Up 3 minutes", "Exited (0) 2 hours ago".
    public let status: String
    /// The compose project and service it belongs to, from compose's labels.
    public let project: String?
    public let service: String?
    /// Published ports: "8080→80/tcp".
    public let ports: [String]
    public var created = Date(timeIntervalSince1970: 0)
    /// The command it runs, as `docker ps` shows it.
    public var command = ""
    /// The named volumes it mounts.
    public var dependencies: [String] = []
    public var volumes: [String] = []

    public var isRunning: Bool { state == "running" }

    /// The published ports on this Mac, as numbers to open in a browser.
    public var publishedPorts: [Int] {
        ports.compactMap { port in port.contains("→") ? port.split(separator: "→").first.flatMap { Int($0) } : nil }
    }
}

/// What `docker inspect` adds to a listed container: how it was made and what it is attached to.
public struct DockerContainerDetails: Sendable, Equatable {
    public struct Mount: Sendable, Equatable, Hashable {
        public let kind: String
        public let source: String
        public let destination: String
        public let readOnly: Bool
    }

    public struct Network: Sendable, Equatable, Hashable {
        public let name: String
        public let address: String
    }

    public var started: Date?
    public var finished: Date?
    public var exitCode: Int?
    public var health: String?
    public var restartPolicy: String?
    public var restarts = 0
    public var workingDirectory: String?
    public var entrypoint: [String] = []
    public var command: [String] = []
    /// The environment's variable names; their values may be secrets and aren't kept.
    public var environment: [String] = []
    public var mounts: [Mount] = []
    public var networks: [Network] = []
    public var platform: String?
}

public struct DockerImage: Identifiable, Hashable, Sendable {
    public let id: String
    public let tags: [String]
    public let size: Int64
    public let created: Date
}

public struct DockerVolume: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let driver: String
    public let project: String?
    public var created: Date?
}

/// A port of a container, published on this Mac or only open inside: `8080` → `80/tcp`.
public struct DockerPort: Hashable, Sendable {
    /// The port on this Mac; nil when it isn't published.
    public var host: Int?
    public var container: Int
    /// tcp or udp.
    public var kind: String

    public init(host: Int?, container: Int, kind: String = "tcp") {
        self.host = host
        self.container = container
        self.kind = kind
    }

    var key: String { "\(container)/\(kind)" }
}

/// What a clean-up removed.
public struct DockerPruned: Sendable, Equatable {
    public let count: Int
    public let reclaimed: Int64
}

/// What a new container is made with, as `docker run -d` would.
public struct DockerRun: Sendable {
    public var image: String
    public var name = ""
    public var ports: [DockerPort] = []
    /// `KEY=value`.
    public var environment: [String] = []
    /// A named volume or a path on this Mac, and where it goes inside.
    public var mounts: [(source: String, target: String)] = []
    public var command: [String] = []
    public var network: String?
    public var loopbackOnly = false
    public var restartUnlessStopped = false
    /// `linux/amd64` or `linux/arm64`, as `docker run --platform`; nil runs the image as it is. An amd64 image
    /// runs on Apple silicon through Rosetta in the engine's machine.
    public var platform: String?

    public init(image: String) { self.image = image }
}

/// The Docker Engine API (docs.docker.com/reference/api/engine), the part AI Studio uses, over the transport given.
public struct DockerAPI: Sendable {
    let transport: any DockerTransport

    public init(transport: any DockerTransport) { self.transport = transport }

    public init(socket: URL) { self.init(transport: UnixSocketTransport(socket: socket)) }

    func call(_ method: String, _ path: String, body: Data? = nil, accepting codes: ClosedRange<Int> = 200...299) async throws -> Data {
        let (status, data) = try await transport.send(method, path, body: body)
        guard codes.contains(status) || status == 304 else {
            var message = "Docker answered \(status)."
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = object["message"] as? String { message = text }
            throw EngineError(message)
        }
        return data
    }

    func json(_ method: String, _ path: String) async throws -> Any {
        try JSONSerialization.jsonObject(with: try await call(method, path))
    }

    /// The engine's version, as `docker version` shows it.
    public func version() async throws -> String {
        let object = try await json("GET", "/version") as? [String: Any]
        return object?["Version"] as? String ?? "?"
    }

    public func containers() async throws -> [DockerContainer] {
        guard let list = try await json("GET", "/containers/json?all=1") as? [[String: Any]] else { return [] }
        return list.compactMap(Self.container)
    }

    static func container(_ object: [String: Any]) -> DockerContainer? {
        guard let id = object["Id"] as? String else { return nil }
        let labels = object["Labels"] as? [String: String] ?? [:]
        let name = ((object["Names"] as? [String])?.first ?? String(id.prefix(12))).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let ports = (object["Ports"] as? [[String: Any]] ?? []).compactMap { port -> String? in
            guard let inside = port["PrivatePort"] as? Int else { return nil }
            let kind = port["Type"] as? String ?? "tcp"
            if let outside = port["PublicPort"] as? Int { return "\(outside)→\(inside)/\(kind)" }
            return "\(inside)/\(kind)"
        }
        return DockerContainer(id: id, name: name, image: object["Image"] as? String ?? "", state: object["State"] as? String ?? "",
                               status: object["Status"] as? String ?? "", project: labels["com.docker.compose.project"],
                               service: labels["com.docker.compose.service"], ports: Array(Set(ports)).sorted(),
                               created: Date(timeIntervalSince1970: (object["Created"] as? Double) ?? 0),
                               command: object["Command"] as? String ?? "",
                               dependencies: (labels["com.docker.compose.depends_on"] ?? "").split(separator: ",")
                                   .compactMap { $0.split(separator: ":").first.map(String.init) }.sorted(),
                               volumes: (object["Mounts"] as? [[String: Any]] ?? []).compactMap { $0["Type"] as? String == "volume" ? $0["Name"] as? String : nil })
    }

    /// The container as `docker inspect` shows it.
    public func inspect(_ id: String) async throws -> DockerContainerDetails {
        guard let object = try await json("GET", "/containers/\(Self.escaped(id))/json") as? [String: Any] else { throw EngineError("Docker's answer isn't an object.") }
        return Self.details(object)
    }

    static func details(_ object: [String: Any]) -> DockerContainerDetails {
        func date(_ text: Any?) -> Date? {
            guard let text = text as? String, !text.hasPrefix("0001-") else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            // Docker writes nanoseconds; the formatter reads up to milliseconds.
            let trimmed = text.replacingOccurrences(of: #"(\.\d{3})\d+"#, with: "$1", options: .regularExpression)
            return formatter.date(from: trimmed) ?? ISO8601DateFormatter().date(from: trimmed)
        }
        let state = object["State"] as? [String: Any] ?? [:]
        let config = object["Config"] as? [String: Any] ?? [:]
        let host = object["HostConfig"] as? [String: Any] ?? [:]
        var details = DockerContainerDetails()
        details.started = date(state["StartedAt"])
        details.finished = (state["Running"] as? Bool) == true ? nil : date(state["FinishedAt"])
        details.exitCode = (state["Running"] as? Bool) == true ? nil : state["ExitCode"] as? Int
        details.health = (state["Health"] as? [String: Any])?["Status"] as? String
        if let policy = (host["RestartPolicy"] as? [String: Any])?["Name"] as? String, !policy.isEmpty, policy != "no" { details.restartPolicy = policy }
        details.restarts = object["RestartCount"] as? Int ?? 0
        if let directory = config["WorkingDir"] as? String, !directory.isEmpty { details.workingDirectory = directory }
        details.entrypoint = config["Entrypoint"] as? [String] ?? []
        details.command = config["Cmd"] as? [String] ?? []
        details.environment = (config["Env"] as? [String] ?? []).map { String($0.split(separator: "=", maxSplits: 1).first ?? "") }.filter { !$0.isEmpty }
        details.mounts = (object["Mounts"] as? [[String: Any]] ?? []).map {
            DockerContainerDetails.Mount(kind: $0["Type"] as? String ?? "", source: ($0["Name"] as? String) ?? ($0["Source"] as? String) ?? "",
                                         destination: $0["Destination"] as? String ?? "", readOnly: ($0["RW"] as? Bool) == false)
        }
        let networks = (object["NetworkSettings"] as? [String: Any])?["Networks"] as? [String: [String: Any]] ?? [:]
        details.networks = networks.keys.sorted().map { DockerContainerDetails.Network(name: $0, address: networks[$0]?["IPAddress"] as? String ?? "") }
        details.platform = object["Platform"] as? String
        return details
    }

    public func images() async throws -> [DockerImage] {
        guard let list = try await json("GET", "/images/json") as? [[String: Any]] else { return [] }
        return list.compactMap { object in
            guard let id = object["Id"] as? String else { return nil }
            let tags = (object["RepoTags"] as? [String] ?? []).filter { $0 != "<none>:<none>" }
            return DockerImage(id: id, tags: tags, size: (object["Size"] as? NSNumber)?.int64Value ?? 0,
                               created: Date(timeIntervalSince1970: (object["Created"] as? Double) ?? 0))
        }
    }

    public func volumes() async throws -> [DockerVolume] {
        guard let object = try await json("GET", "/volumes") as? [String: Any], let list = object["Volumes"] as? [[String: Any]] else { return [] }
        return list.compactMap { volume in
            guard let name = volume["Name"] as? String else { return nil }
            let labels = volume["Labels"] as? [String: String] ?? [:]
            let created = (volume["CreatedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            return DockerVolume(name: name, driver: volume["Driver"] as? String ?? "", project: labels["com.docker.compose.project"], created: created)
        }
    }

    static func escaped(_ id: String) -> String { id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id }

    public func start(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/start") }
    public func stop(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/stop") }
    public func restart(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/restart") }
    public func removeContainer(_ id: String) async throws { _ = try await call("DELETE", "/containers/\(Self.escaped(id))?force=1&v=0") }
    public func removeImage(_ id: String) async throws { _ = try await call("DELETE", "/images/\(Self.escaped(id))") }
    public func removeVolume(_ name: String) async throws { _ = try await call("DELETE", "/volumes/\(Self.escaped(name))") }

    // MARK: Clean-up and sizes

    /// Images no container uses — not only untagged ones — as `docker image prune -a`.
    public func pruneImages() async throws -> DockerPruned {
        try Self.pruned(await json("POST", "/images/prune?filters=" + Self.filters(["dangling": ["false"]])), list: "ImagesDeleted")
    }

    /// Volumes no container mounts, named ones too, as `docker volume prune -a`.
    public func pruneVolumes() async throws -> DockerPruned {
        try Self.pruned(await json("POST", "/volumes/prune?filters=" + Self.filters(["all": ["true"]])), list: "VolumesDeleted")
    }

    /// Containers that don't run, as `docker container prune`.
    public func pruneContainers() async throws -> DockerPruned {
        try Self.pruned(await json("POST", "/containers/prune"), list: "ContainersDeleted")
    }

    static func filters(_ filters: [String: [String]]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: filters, options: .sortedKeys)) ?? Data()
        return String(decoding: data, as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    static func pruned(_ answer: Any, list: String) -> DockerPruned {
        let object = answer as? [String: Any] ?? [:]
        return DockerPruned(count: (object[list] as? [Any])?.count ?? 0, reclaimed: (object["SpaceReclaimed"] as? NSNumber)?.int64Value ?? 0)
    }

    /// Each volume's size on the engine's disk, as `docker system df -v` counts it; the engine walks the volumes,
    /// so it takes a moment.
    public func volumeSizes() async throws -> [String: Int64] {
        let object = try await json("GET", "/system/df?type=volume") as? [String: Any]
        var sizes: [String: Int64] = [:]
        for volume in object?["Volumes"] as? [[String: Any]] ?? [] {
            guard let name = volume["Name"] as? String, let size = ((volume["UsageData"] as? [String: Any])?["Size"] as? NSNumber)?.int64Value, size >= 0 else { continue }
            sizes[name] = size
        }
        return sizes
    }

    // MARK: Ports and new containers

    /// Every port of the container: those published on this Mac, and those its image opens that aren't.
    public func ports(of id: String) async throws -> [DockerPort] {
        guard let object = try await json("GET", "/containers/\(Self.escaped(id))/json") as? [String: Any] else { return [] }
        return Self.ports(inspected: object)
    }

    static func ports(inspected object: [String: Any]) -> [DockerPort] {
        let exposed = ((object["Config"] as? [String: Any])?["ExposedPorts"] as? [String: Any] ?? [:]).keys
        let bindings = (object["HostConfig"] as? [String: Any])?["PortBindings"] as? [String: [[String: Any]]] ?? [:]
        var ports: [DockerPort] = []
        for key in Set(exposed).union(bindings.keys) {
            let parts = key.split(separator: "/")
            guard let inside = parts.first.flatMap({ Int($0) }) else { continue }
            let kind = parts.count > 1 ? String(parts[1]) : "tcp"
            let hosts = (bindings[key] ?? []).compactMap { ($0["HostPort"] as? String).flatMap(Int.init) }
            if hosts.isEmpty { ports.append(DockerPort(host: nil, container: inside, kind: kind)) }
            for host in Set(hosts) { ports.append(DockerPort(host: host, container: inside, kind: kind)) }
        }
        return ports.sorted { ($0.container, $0.host ?? 0) < ($1.container, $1.host ?? 0) }
    }

    /// The create request for the container `docker inspect` showed, with `ports` published instead of its own:
    /// the body, the network it is created on and the others it is connected to afterwards.
    /// `imagePorts` are those its image exposes: they stay open; a port taken out of `ports` otherwise goes.
    static func recreation(of object: [String: Any], ports: [DockerPort], imagePorts: [DockerPort] = []) -> (body: [String: Any], others: [(String, [String: Any])]) {
        var config = object["Config"] as? [String: Any] ?? [:]
        var host = object["HostConfig"] as? [String: Any] ?? [:]
        var exposed: [String: Any] = [:]
        for port in imagePorts { exposed[port.key] = [String: Any]() }
        // Its volumes — anonymous ones too, which a new container would get afresh, empty — are mounted again.
        var binds = host["Binds"] as? [String] ?? []
        let covered = Set(binds.compactMap { $0.split(separator: ":").dropFirst().first.map(String.init) })
            .union((host["Mounts"] as? [[String: Any]] ?? []).compactMap { $0["Target"] as? String })
        for mount in object["Mounts"] as? [[String: Any]] ?? [] where mount["Type"] as? String == "volume" {
            guard let name = mount["Name"] as? String, let target = mount["Destination"] as? String, !covered.contains(target) else { continue }
            binds.append("\(name):\(target)" + ((mount["RW"] as? Bool) == false ? ":ro" : ""))
        }
        if !binds.isEmpty { host["Binds"] = binds }
        var bindings: [String: [[String: String]]] = [:]
        for port in ports {
            exposed[port.key] = [String: Any]()
            if let outside = port.host { bindings[port.key, default: []].append(["HostIp": "", "HostPort": "\(outside)"]) }
        }
        config["ExposedPorts"] = exposed
        host["PortBindings"] = bindings
        // Its old ID was its hostname and an alias: the new one gets its own.
        let oldID = String((object["Id"] as? String ?? "").prefix(12))
        if config["Hostname"] as? String == oldID { config.removeValue(forKey: "Hostname") }
        let networks = (object["NetworkSettings"] as? [String: Any])?["Networks"] as? [String: [String: Any]] ?? [:]
        func endpoint(_ settings: [String: Any]) -> [String: Any] {
            var endpoint: [String: Any] = [:]
            if let aliases = (settings["Aliases"] as? [String])?.filter({ $0 != oldID }), !aliases.isEmpty { endpoint["Aliases"] = aliases }
            if let ipam = settings["IPAMConfig"] as? [String: Any], !ipam.isEmpty { endpoint["IPAMConfig"] = ipam }
            return endpoint
        }
        let mode = host["NetworkMode"] as? String ?? ""
        let primary = networks[mode] != nil ? mode : networks.keys.sorted().first
        var body = config
        body["HostConfig"] = host
        if let primary, let settings = networks[primary] {
            body["NetworkingConfig"] = ["EndpointsConfig": [primary: endpoint(settings)]]
        }
        let others = networks.keys.sorted().filter { $0 != primary }.map { ($0, endpoint(networks[$0] ?? [:])) }
        return (body, others)
    }

    /// The container made again as it was, with `ports` published: Docker can't change a container's ports, so
    /// `docker run` again is how it is done by hand. The old one is set aside first and comes back if the new one
    /// can't be made or started; its volumes stay, files written outside them don't. Returns the new one's ID.
    @discardableResult
    public func publish(_ id: String, ports: [DockerPort]) async throws -> String {
        guard let object = try await json("GET", "/containers/\(Self.escaped(id))/json") as? [String: Any] else { throw EngineError("Docker's answer isn't an object.") }
        let name = (object["Name"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let running = ((object["State"] as? [String: Any])?["Running"] as? Bool) == true
        let imagePorts = (try? await exposedPorts(ofImage: object["Image"] as? String ?? "")) ?? []
        let (body, others) = Self.recreation(of: object, ports: ports, imagePorts: imagePorts)
        let aside = "\(name)-replaced-\(Int(Date().timeIntervalSince1970))"
        _ = try await call("POST", "/containers/\(Self.escaped(id))/rename?name=\(Self.query(aside))")
        func putBack() async {
            _ = try? await call("POST", "/containers/\(Self.escaped(id))/rename?name=\(Self.query(name))")
            if running { _ = try? await call("POST", "/containers/\(Self.escaped(id))/start") }
        }
        if running { _ = try? await call("POST", "/containers/\(Self.escaped(id))/stop") }
        let newID: String
        do {
            let created = try await call("POST", "/containers/create?name=\(Self.query(name))", body: try JSONSerialization.data(withJSONObject: body))
            guard let made = (try JSONSerialization.jsonObject(with: created) as? [String: Any])?["Id"] as? String else { throw EngineError("Docker didn't make the container.") }
            newID = made
        } catch {
            await putBack()
            throw error
        }
        do {
            for (network, endpoint) in others {
                _ = try await call("POST", "/networks/\(Self.escaped(network))/connect",
                                   body: try JSONSerialization.data(withJSONObject: ["Container": newID, "EndpointConfig": endpoint]))
            }
            if running { _ = try await call("POST", "/containers/\(Self.escaped(newID))/start") }
        } catch {
            _ = try? await call("DELETE", "/containers/\(Self.escaped(newID))?force=1&v=0")
            await putBack()
            throw error
        }
        _ = try? await call("DELETE", "/containers/\(Self.escaped(id))?force=1&v=0")
        return newID
    }

    /// The ports an image says it listens on (`EXPOSE`), not published.
    /// The CPU the image is built for, as Docker names it: `arm64`, `amd64`.
    public func architecture(ofImage id: String) async throws -> String? {
        (try await json("GET", "/images/\(Self.escaped(id))/json") as? [String: Any])?["Architecture"] as? String
    }

    public func exposedPorts(ofImage id: String) async throws -> [DockerPort] {
        guard let object = try await json("GET", "/images/\(Self.escaped(id))/json") as? [String: Any] else { return [] }
        return Self.ports(inspected: ["Config": object["Config"] ?? [:]])
    }

    /// Makes and starts a container, as `docker run -d`; the image must be on the engine. Returns its ID.
    @discardableResult
    public func run(_ run: DockerRun) async throws -> String {
        var exposed: [String: Any] = [:]
        var bindings: [String: [[String: String]]] = [:]
        for port in run.ports {
            exposed[port.key] = [String: Any]()
            if let outside = port.host { bindings[port.key, default: []].append(["HostIp": run.loopbackOnly ? "127.0.0.1" : "", "HostPort": "\(outside)"]) }
        }
        var host: [String: Any] = ["PortBindings": bindings, "Binds": run.mounts.map { "\($0.source):\($0.target)" }]
        if let network = run.network { host["NetworkMode"] = network }
        if run.restartUnlessStopped { host["RestartPolicy"] = ["Name": "unless-stopped"] }
        var body: [String: Any] = ["Image": run.image, "Env": run.environment, "ExposedPorts": exposed, "HostConfig": host]
        if !run.command.isEmpty { body["Cmd"] = run.command }
        let name = run.name.trimmingCharacters(in: .whitespaces)
        let query = [name.isEmpty ? nil : "name=\(Self.query(name))", run.platform.map { "platform=\(Self.query($0))" }].compactMap(\.self)
        let created = try await call("POST", "/containers/create" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")), body: try JSONSerialization.data(withJSONObject: body))
        guard let id = (try JSONSerialization.jsonObject(with: created) as? [String: Any])?["Id"] as? String else { throw EngineError("Docker didn't make the container.") }
        do {
            _ = try await call("POST", "/containers/\(Self.escaped(id))/start")
        } catch {
            _ = try? await call("DELETE", "/containers/\(Self.escaped(id))?force=1&v=0")
            throw error
        }
        return id
    }

    static func query(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_."))) ?? text }

    /// Pulls `image` (`name:tag`), waiting until it is done; with `platform` (`linux/amd64`) that CPU's build
    /// of it, which the tag then names on this engine.
    public func pull(_ image: String, platform: String? = nil) async throws {
        // A registry can include its own port. The tag belongs to the last path component.
        let separator = image.lastIndex(of: "@") ?? image.lastIndex(of: ":").flatMap {
            image[$0...].contains("/") ? nil : $0
        }
        let name = separator.map { String(image[..<$0]) } ?? image
        let tag = separator.map { String(image[image.index(after: $0)...]) } ?? "latest"
        guard !name.isEmpty, !tag.isEmpty else { throw EngineError("Invalid image reference.") }
        let data = try await call("POST", "/images/create?fromImage=\(Self.query(name))&tag=\(Self.query(tag))" + (platform.map { "&platform=\(Self.query($0))" } ?? ""))
        // Pull's stream reports a failure as a line with an error, after a 200.
        for line in data.split(separator: 0x0A) {
            if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let error = object["error"] as? String {
                throw EngineError(error)
            }
        }
    }

    /// Runs a command inside a running container through `sh -c`, as `docker exec` does, and returns what it
    /// printed (stdout and stderr together) and its exit code.
    public func exec(_ id: String, command: String, workingDirectory: String? = nil) async throws -> (output: String, exitCode: Int?) {
        var create: [String: Any] = ["AttachStdout": true, "AttachStderr": true, "Tty": false, "Cmd": ["sh", "-c", command]]
        if let workingDirectory, !workingDirectory.isEmpty { create["WorkingDir"] = workingDirectory }
        let created = try await call("POST", "/containers/\(Self.escaped(id))/exec", body: try JSONSerialization.data(withJSONObject: create))
        guard let execID = (try? JSONSerialization.jsonObject(with: created) as? [String: Any])?["Id"] as? String else {
            throw EngineError("The Docker Engine didn’t start the command.")
        }
        let output = try await call("POST", "/exec/\(Self.escaped(execID))/start", body: try JSONSerialization.data(withJSONObject: ["Detach": false, "Tty": false]))
        let inspected = try? await json("GET", "/exec/\(Self.escaped(execID))/json") as? [String: Any]
        return (String(decoding: Self.demultiplexed(output), as: UTF8.self), inspected?["ExitCode"] as? Int)
    }

    public struct Resources: Sendable {
        public let cpuPercent: Double?
        public let memory: Int64?
        public let limit: Int64?

        init(_ data: [String: Any]) {
            let memoryStats = data["memory_stats"] as? [String: Any]
            memory = memoryStats?["usage"] as? Int64
            limit = memoryStats?["limit"] as? Int64
            let current = data["cpu_stats"] as? [String: Any]
            let previous = data["precpu_stats"] as? [String: Any]
            if let cpu = (current?["cpu_usage"] as? [String: Any])?["total_usage"] as? Double,
               let prior = (previous?["cpu_usage"] as? [String: Any])?["total_usage"] as? Double,
               let system = current?["system_cpu_usage"] as? Double,
               let last = previous?["system_cpu_usage"] as? Double,
               let cores = current?["online_cpus"] as? Double,
               cores > 0, cpu >= prior, system > last {
                cpuPercent = (cpu - prior) / (system - last) * cores * 100
            } else { cpuPercent = nil }
        }
    }

    public func resources(_ id: String) async throws -> Resources {
        let response = try await json("GET", "/containers/\(Self.escaped(id))/stats?stream=false")
        guard let data = response as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        return Resources(data)
    }

    /// A container's last `tail` lines of output, stdout and stderr together.
    public func logs(_ id: String, tail: Int = 500) async throws -> String {
        let data = try await call("GET", "/containers/\(Self.escaped(id))/logs?stdout=1&stderr=1&timestamps=0&tail=\(tail)")
        return String(decoding: Self.demultiplexed(data), as: UTF8.self)
    }

    /// Docker's log stream for a container without a terminal: frames of an 8-byte header (stream, 0, 0, 0, size
    /// big-endian) and their bytes; a container with a terminal sends its bytes as they are.
    static func demultiplexed(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, [0, 1, 2].contains(bytes[0]), bytes[1] == 0, bytes[2] == 0, bytes[3] == 0 else { return data }
        var result = Data()
        var index = 0
        while index + 8 <= bytes.count {
            let size = Int(bytes[index + 4]) << 24 | Int(bytes[index + 5]) << 16 | Int(bytes[index + 6]) << 8 | Int(bytes[index + 7])
            let start = index + 8
            let end = min(bytes.count, start + size)
            result.append(contentsOf: bytes[start..<end])
            index = end
        }
        return result
    }
}
