import Databases
import Foundation
import Network

/// A pod's streams over one WebSocket, as Kubernetes multiplexes them (`v4.channel.k8s.io`): every message starts
/// with its channel — for exec and attach 0 is input, 1 output, 2 errors, 3 the outcome, 4 the terminal's size;
/// for a port forward 0 is the data and 1 the errors.
public actor KubeStream {
    public struct Message: Sendable {
        public let channel: UInt8
        public let data: Data
    }

    private let task: URLSessionWebSocketTask
    public nonisolated let messages: AsyncThrowingStream<Message, any Error>

    init(task: URLSessionWebSocketTask) {
        self.task = task
        let (messages, continuation) = AsyncThrowingStream<Message, any Error>.makeStream()
        self.messages = messages
        task.resume()
        Task {
            do {
                while true {
                    switch try await task.receive() {
                    case .data(let data) where !data.isEmpty:
                        continuation.yield(Message(channel: data[data.startIndex], data: data.dropFirst()))
                    default:
                        continue
                    }
                }
            } catch {
                // A clean close by the server is the end, not a failure.
                if task.closeCode == .normalClosure || task.closeCode == .goingAway {
                    continuation.finish()
                } else {
                    let status = (task.response as? HTTPURLResponse)?.statusCode
                    let message = status.map { "The API server refused the stream (\($0) \(HTTPURLResponse.localizedString(forStatusCode: $0)))." }
                    continuation.finish(throwing: message.map { KubeClient.Failure(message: $0, status: status) } ?? error)
                }
            }
        }
        continuation.onTermination = { _ in task.cancel(with: .normalClosure, reason: nil) }
    }

    public func send(_ data: Data, on channel: UInt8 = 0) async throws {
        try await task.send(.data(Data([channel]) + data))
    }

    /// Tells the process its terminal's size.
    public func resize(columns: Int, rows: Int) async {
        let size = Data(#"{"Width":\#(columns),"Height":\#(rows)}"#.utf8)
        try? await send(size, on: 4)
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

extension KubeClient {
    /// A command in a pod's container, with a terminal when `tty`: a shell, as `kubectl exec -it` runs it.
    public func exec(pod: String, namespace: String, container: String, command: [String], tty: Bool = true) async throws -> KubeStream {
        var query = [URLQueryItem(name: "container", value: container), URLQueryItem(name: "stdin", value: "true"),
                     URLQueryItem(name: "stdout", value: "true"), URLQueryItem(name: "stderr", value: tty ? "false" : "true"),
                     URLQueryItem(name: "tty", value: tty ? "true" : "false")]
        query += command.map { URLQueryItem(name: "command", value: $0) }
        return try await stream(KubeKind.pods.path(of: pod, namespace: namespace) + "/exec", query: query)
    }

    /// The running process of a container — the debug container's shell.
    public func attach(pod: String, namespace: String, container: String) async throws -> KubeStream {
        try await stream(KubeKind.pods.path(of: pod, namespace: namespace) + "/attach",
                         query: [URLQueryItem(name: "container", value: container), URLQueryItem(name: "stdin", value: "true"),
                                 URLQueryItem(name: "stdout", value: "true"), URLQueryItem(name: "tty", value: "true")])
    }

    /// One connection to a pod's port.
    public func portStream(pod: String, namespace: String, port: Int) async throws -> KubeStream {
        try await stream(KubeKind.pods.path(of: pod, namespace: namespace) + "/portforward", query: [URLQueryItem(name: "ports", value: String(port))])
    }

    /// Adds an ephemeral container to the pod — a shell beside the target container, sharing its processes —
    /// as `kubectl debug -it --target` does, and waits until it runs. It stays in the pod until the pod is replaced.
    public func addDebugContainer(pod: String, namespace: String, target: String, image: String) async throws -> String {
        let name = "ai-studio-debug-" + UUID().uuidString.prefix(5).lowercased()
        let container: JSONNode = .object([
            .init(key: "name", value: .string(name)), .init(key: "image", value: .string(image)),
            .init(key: "command", value: .array([.string("sh")])), .init(key: "stdin", value: .bool(true)), .init(key: "tty", value: .bool(true)),
            .init(key: "targetContainerName", value: .string(target)), .init(key: "terminationMessagePolicy", value: .string("File")),
        ])
        let patch: JSONNode = .object([.init(key: "spec", value: .object([.init(key: "ephemeralContainers", value: .array([container]))]))])
        _ = try await change("PATCH", KubeKind.pods.path(of: pod, namespace: namespace) + "/ephemeralcontainers",
                             body: Data(patch.json.utf8), type: "application/strategic-merge-patch+json")
        // Pulling the image may take a while; a minute at most.
        for _ in 0..<60 {
            let object = try await get(KubeKind.pods.path(of: pod, namespace: namespace))
            let status = object.at("status", "ephemeralContainerStatuses")?.items.first { $0["name"]?.string == name }
            if status?.at("state", "running") != nil { return name }
            if let waiting = status?.at("state", "waiting", "reason")?.string, ["ErrImagePull", "ImagePullBackOff", "InvalidImageName"].contains(waiting) {
                throw Failure(message: "The debug image \(image) can't be pulled: \(status?.at("state", "waiting", "message")?.string ?? waiting)", status: nil)
            }
            if let terminated = status?.at("state", "terminated") {
                throw Failure(message: "The debug container ended: \(terminated["reason"]?.string ?? "")", status: nil)
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure(message: "The debug container didn't start within a minute.", status: nil)
    }
}

/// A port of a pod on this Mac: each connection to 127.0.0.1:`localPort` is carried to the pod's port over its own
/// stream, as `kubectl port-forward` does.
public final class KubePortForward: @unchecked Sendable {
    public let pod: String
    public let namespace: String
    public let remotePort: Int
    public private(set) var localPort: UInt16 = 0
    private let client: KubeClient
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ai-studio.port-forward")
    private let lock = NSLock()
    /// Connections being served, closed with the forward.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    public init(client: KubeClient, pod: String, namespace: String, remotePort: Int, localPort: UInt16 = 0) throws {
        self.client = client
        self.pod = pod
        self.namespace = namespace
        self.remotePort = remotePort
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: localPort) ?? .any)
        listener = try NWListener(using: parameters)
    }

    /// Listens; the port this Mac took.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.keep(connection) else { connection.cancel(); return }
            Task { await self.serve(connection) }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: if once.first() { continuation.resume(returning: listener?.port?.rawValue ?? 0) }
                case .failed(let error): if once.first() { continuation.resume(throwing: error) }
                case .cancelled: if once.first() { continuation.resume(throwing: CancellationError()) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        localPort = port
        return port
    }

    /// Stops listening and closes the connections still open; their streams to the pod end with them.
    public func stop() {
        let open = lock.withLock {
            stopped = true
            defer { connections = [:] }
            return Array(connections.values)
        }
        listener.cancel()
        for connection in open { connection.cancel() }
    }

    deinit {
        stop()
    }

    private func keep(_ connection: NWConnection) -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            connections[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    private func forget(_ connection: NWConnection) {
        _ = lock.withLock { connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    private func serve(_ connection: NWConnection) async {
        connection.start(queue: queue)
        let stream: KubeStream
        do {
            stream = try await client.portStream(pod: pod, namespace: namespace, port: remotePort)
        } catch {
            connection.cancel()
            forget(connection)
            return
        }
        // From the pod: each channel's first two bytes name the port, then the data.
        let fromPod = Task {
            var named: Set<UInt8> = []
            do {
                for try await message in stream.messages {
                    var data = message.data
                    if !named.contains(message.channel) {
                        named.insert(message.channel)
                        data = data.dropFirst(2)
                    }
                    if message.channel == 0, !data.isEmpty {
                        await Self.send(data, on: connection)
                    } else if message.channel == 1, !data.isEmpty {
                        break
                    }
                }
            } catch {}
            connection.cancel()
        }
        // To the pod, until this Mac's side closes.
        while let data = await Self.receive(on: connection) {
            if data.isEmpty { continue }
            do { try await stream.send(data) } catch { break }
        }
        await stream.close()
        fromPod.cancel()
        connection.cancel()
        forget(connection)
    }

    private static func receive(on connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) } else if isComplete || error != nil { continuation.resume(returning: nil) } else { continuation.resume(returning: Data()) }
            }
        }
    }

    private static func send(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}

/// True the first time only, from any thread.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
