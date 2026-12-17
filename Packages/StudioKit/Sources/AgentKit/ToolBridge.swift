import Foundation
import Network
import Synchronization

/// AI Studio's tools for agents that run as programs of their own — Claude Code, Codex, any ACP agent: every engine
/// works by one scenario, with the same task tools and project servers, through the same permission gate. The app
/// listens on a Unix socket only its user can open; `AIStudio mcp tools`, started by the agent as an MCP server,
/// asks it what tools a conversation has and calls them there. A conversation is named by a token it registers.
public final class ToolBridge: Sendable {
    public static let shared = ToolBridge()

    /// What a conversation offers: its tools, and how a call is made — permission asked — there.
    public struct Registration: Sendable {
        public let tools: @Sendable () async -> [ToolSpec]
        public let call: @Sendable (_ name: String, _ arguments: JSONValue) async -> ToolResult

        public init(tools: @escaping @Sendable () async -> [ToolSpec], call: @escaping @Sendable (String, JSONValue) async -> ToolResult) {
            self.tools = tools
            self.call = call
        }
    }

    /// The environment variables the MCP server finds the bridge by.
    public static let socketVariable = "AI_STUDIO_TOOLS_SOCKET"
    public static let tokenVariable = "AI_STUDIO_TOOLS_TOKEN"

    public let socketPath: String
    private let registrations = Mutex<[String: Registration]>([:])
    private let subscribers = Mutex<[ObjectIdentifier: (token: String, connection: NWConnection)]>([:])
    private let listener = Mutex<NWListener?>(nil)

    public init(socketPath: String = FileManager.default.temporaryDirectory.appending(path: "ais-tools-\(getpid()).sock").path(percentEncoded: false)) {
        self.socketPath = socketPath
    }

    /// Offers a conversation's tools; the token goes to its MCP server. Listening starts with the first.
    public func register(_ registration: Registration) throws -> String {
        try listen()
        let token = UUID().uuidString
        registrations.withLock { $0[token] = registration }
        return token
    }

    public func unregister(_ token: String) {
        registrations.withLock { $0[token] = nil }
        subscribers.withLock { $0 = $0.filter { $0.value.token != token } }
    }

    /// Invalidate only the clients of this conversation. They fetch a fresh list on their existing socket.
    public func toolsChanged(_ token: String) {
        let clients = subscribers.withLock { $0.values.filter { $0.token == token } }
        for client in clients {
            client.connection.send(content: Self.encode(.object(["toolsChanged": .bool(true)])), completion: .idempotent)
        }
    }

    /// The environment for `AIStudio mcp tools` serving the conversation with `token`.
    public func environment(token: String) -> [String: String] {
        [Self.socketVariable: socketPath, Self.tokenVariable: token]
    }

    private func listen() throws {
        try listener.withLock { listener in
            guard listener == nil else { return }
            unlink(socketPath)
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .unix(path: socketPath)
            let started = try NWListener(using: parameters)
            started.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            started.start(queue: .global())
            listener = started
        }
        // Only this user may connect: the socket gives what the user's agents may do.
        var waited = 0
        while !FileManager.default.fileExists(atPath: socketPath), waited < 100 {
            usleep(10_000)
            waited += 1
        }
        chmod(socketPath, 0o600)
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        Self.readLines(connection, closed: { [weak self] in
            _ = self?.subscribers.withLock { $0.removeValue(forKey: ObjectIdentifier(connection)) }
        }) { [weak self] line in
            guard let self else { return nil }
            return await self.answer(line, connection: connection)
        }
    }

    /// One request, one answer, the request's `id` in it: `{"id", "token", "op": "list"}` → `{"id", "tools": [...]}`;
    /// `{"id", "token", "op": "call", "name", "arguments"}` → `{"id", "content", "isError"}`.
    private func answer(_ line: Data, connection: NWConnection) async -> Data {
        let request = try? JSONDecoder().decode(JSONValue.self, from: line)
        guard case .object(var reply) = await answer(request, connection: connection) else { return Self.encode(.object([:])) }
        if let id = request?["id"] { reply["id"] = id }
        return Self.encode(.object(reply))
    }

    private func answer(_ request: JSONValue?, connection: NWConnection) async -> JSONValue {
        guard let request, let token = request["token"]?.stringValue,
              let registration = registrations.withLock({ $0[token] }) else {
            return .object(["error": .string("This conversation is gone; ask again in AI Studio.")])
        }
        switch request["op"]?.stringValue {
        case "list":
            if request["watch"] == .bool(true) {
                subscribers.withLock { $0[ObjectIdentifier(connection)] = (token, connection) }
            }
            let specs = await registration.tools()
            let tools = specs.map { spec in
                JSONValue.object(["name": .string(spec.name), "description": .string(spec.description), "inputSchema": spec.inputSchema])
            }
            return .object(["tools": .array(tools)])
        case "call":
            let result = await registration.call(request["name"]?.stringValue ?? "", request["arguments"] ?? .object([:]))
            var reply: [String: JSONValue] = ["content": .string(result.content), "isError": .bool(result.isError)]
            if !result.images.isEmpty {
                reply["images"] = .array(result.images.map { .object(["mediaType": .string($0.mediaType), "data": .string($0.data.base64EncodedString())]) })
            }
            return .object(reply)
        default:
            return .object(["error": .string("Unknown request.")])
        }
    }

    static func encode(_ value: JSONValue) -> Data {
        ((try? JSONEncoder().encode(value)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// Reads newline-ended requests and answers each as it is done — a long call doesn't hold up a quick list —
    /// the request's id telling the client which answer is whose.
    static func readLines(_ connection: NWConnection, buffer: Data = Data(), answering: Answering = Answering(),
                          closed: @escaping @Sendable () -> Void, answer: @escaping @Sendable (Data) async -> Data?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            var buffer = buffer + (data ?? Data())
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                guard !line.isEmpty else { continue }
                answering.add {
                    guard let reply = await answer(line) else { return }
                    // Done once it has gone out, so closing after it doesn't drop it.
                    await withCheckedContinuation { (sent: CheckedContinuation<Void, Never>) in
                        connection.send(content: reply, completion: .contentProcessed { _ in sent.resume() })
                    }
                }
            }
            if isComplete || error != nil {
                // A client that stops writing still gets the answers to everything it asked on this connection.
                Task {
                    await answering.finish()
                    closed()
                    connection.cancel()
                }
            } else {
                readLines(connection, buffer: buffer, answering: answering, closed: closed, answer: answer)
            }
        }
    }

    /// The answers a connection still owes, kept across its reads; each leaves once it has gone out.
    final class Answering: Sendable {
        private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])

        func add(_ work: @escaping @Sendable () async -> Void) {
            let id = UUID()
            tasks.withLock { tasks in
                tasks[id] = Task { [weak self] in
                    await work()
                    _ = self?.tasks.withLock { $0.removeValue(forKey: id) }
                }
            }
        }

        func finish() async {
            for task in tasks.withLock({ Array($0.values) }) { await task.value }
        }
    }
}

/// The MCP server's side of the bridge: asks the app over its socket. Calls may overlap — an agent runs tools in
/// parallel — so each request has an id, one reader takes the answers off the connection, and each goes to whoever
/// asked with that id.
public actor ToolBridgeClient {
    private let connection: NWConnection
    private let token: String
    private var buffer = Data()
    private var waiting: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var lastID = 0
    private var reading = false
    private var watching = false
    private nonisolated let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public nonisolated var toolChanges: AsyncStream<Void> { updates.stream }

    public init?(environment: [String: String]) {
        guard let path = environment[ToolBridge.socketVariable], let token = environment[ToolBridge.tokenVariable] else { return nil }
        connection = NWConnection(to: .unix(path: path), using: .tcp)
        self.token = token
        connection.start(queue: .global())
    }

    /// The conversation's tools, as the app lists them.
    public func tools(watch: Bool = false) async throws -> [ToolSpec] {
        if watch { watching = true }
        let reply = try await ask(.object(["token": .string(token), "op": .string("list"), "watch": .bool(watching)]))
        if let error = reply["error"]?.stringValue { throw BridgeFailure(message: error) }
        return (reply["tools"]?.arrayValue ?? []).compactMap { tool in
            guard let name = tool["name"]?.stringValue else { return nil }
            return ToolSpec(name: name, description: tool["description"]?.stringValue ?? "", inputSchema: tool["inputSchema"] ?? .object([:]), risk: .read)
        }
    }

    public func call(_ name: String, arguments: JSONValue) async throws -> ToolResult {
        let reply = try await ask(.object(["token": .string(token), "op": .string("call"), "name": .string(name), "arguments": arguments]))
        if let error = reply["error"]?.stringValue { return ToolResult(error, isError: true) }
        let images = (reply["images"]?.arrayValue ?? []).compactMap { image -> ImagePart? in
            guard let type = image["mediaType"]?.stringValue, let data = image["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return ImagePart(mediaType: type, data: data)
        }
        return ToolResult(reply["content"]?.stringValue ?? "", isError: reply["isError"] == .bool(true), images: images)
    }

    private func ask(_ request: JSONValue) async throws -> JSONValue {
        guard case .object(var fields) = request else { throw BridgeFailure(message: "Not a request.") }
        lastID += 1
        let id = lastID
        fields["id"] = .number(Double(id))
        let data = ToolBridge.encode(.object(fields))
        if !reading {
            reading = true
            Task { await read() }
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            connection.send(content: data, completion: .contentProcessed { error in
                guard let error else { return }
                Task { await self.fail(id, error) }
            })
        }
    }

    private func fail(_ id: Int, _ error: any Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    /// Takes answers off the connection while anyone waits, each to its asker; an answer without an id (an older
    /// AI Studio) to the one who asked first.
    private func read() async {
        defer { reading = false }
        while true {
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                guard let reply = try? JSONDecoder().decode(JSONValue.self, from: line) else { continue }
                if reply["toolsChanged"] == .bool(true) {
                    updates.continuation.yield()
                    continue
                }
                let id = reply["id"]?.intValue ?? waiting.keys.min()
                if let id { waiting.removeValue(forKey: id)?.resume(returning: reply) }
            }
            if waiting.isEmpty && !watching { return }
            do {
                buffer += try await receive()
            } catch {
                for continuation in waiting.values { continuation.resume(throwing: error) }
                waiting.removeAll()
                updates.continuation.finish()
                return
            }
        }
    }

    private func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if isComplete { continuation.resume(throwing: BridgeFailure(message: "AI Studio closed the connection.")) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    public func close() {
        updates.continuation.finish()
        connection.cancel()
    }
}

public struct BridgeFailure: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}
