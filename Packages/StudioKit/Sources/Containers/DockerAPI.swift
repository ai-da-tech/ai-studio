import Foundation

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
        return try await Task.detached {
            var request = "\(method) \(path) HTTP/1.1\r\nHost: docker\r\nUser-Agent: AI-Studio\r\nConnection: close\r\n"
            if let body { request += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n" } else if method == "POST" { request += "Content-Length: 0\r\n" }
            var data = Data((request + "\r\n").utf8)
            if let body { data.append(body) }
            let raw = try Self.exchange(data, at: socketPath, timeout: timeout)
            return try HTTPResponse.parse(raw)
        }.value
    }

    static func exchange(_ request: Data, at path: String, timeout: TimeInterval) throws -> Data {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw EngineError("Couldn’t open a socket.") }
        defer { close(descriptor) }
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
        try request.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                guard written > 0 else { throw EngineError("Couldn’t write to the Docker Engine.") }
                sent += written
            }
        }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 { response.append(contentsOf: chunk[0..<count]) } else if count == 0 { break } else {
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
                               command: object["Command"] as? String ?? "")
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
            return DockerVolume(name: name, driver: volume["Driver"] as? String ?? "", project: labels["com.docker.compose.project"])
        }
    }

    static func escaped(_ id: String) -> String { id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id }

    public func start(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/start") }
    public func stop(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/stop") }
    public func restart(_ id: String) async throws { _ = try await call("POST", "/containers/\(Self.escaped(id))/restart") }
    public func removeContainer(_ id: String) async throws { _ = try await call("DELETE", "/containers/\(Self.escaped(id))?force=1&v=0") }
    public func removeImage(_ id: String) async throws { _ = try await call("DELETE", "/images/\(Self.escaped(id))") }
    public func removeVolume(_ name: String) async throws { _ = try await call("DELETE", "/volumes/\(Self.escaped(name))") }

    /// Pulls `image` (`name:tag`), waiting until it is done.
    public func pull(_ image: String) async throws {
        let parts = image.split(separator: ":", maxSplits: 1)
        let name = String(parts[0]).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? String(parts[0])
        let tag = parts.count > 1 ? String(parts[1]) : "latest"
        let data = try await call("POST", "/images/create?fromImage=\(name)&tag=\(tag)")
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
