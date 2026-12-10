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
        Self.readLines(connection) { [weak self] line in
            guard let self else { return nil }
            return await self.answer(line)
        }
    }

    /// One request, one answer: `{"token", "op": "list"}` → `{"tools": [...]}`;
    /// `{"token", "op": "call", "name", "arguments"}` → `{"content", "isError"}`.
    private func answer(_ line: Data) async -> Data {
        guard let request = try? JSONDecoder().decode(JSONValue.self, from: line),
              let token = request["token"]?.stringValue,
              let registration = registrations.withLock({ $0[token] }) else {
            return Self.encode(.object(["error": .string("This conversation is gone; ask again in AI Studio.")]))
        }
        switch request["op"]?.stringValue {
        case "list":
            let specs = await registration.tools()
            let tools = specs.map { spec in
                JSONValue.object(["name": .string(spec.name), "description": .string(spec.description), "inputSchema": spec.inputSchema])
            }
            return Self.encode(.object(["tools": .array(tools)]))
        case "call":
            let result = await registration.call(request["name"]?.stringValue ?? "", request["arguments"] ?? .object([:]))
            return Self.encode(.object(["content": .string(result.content), "isError": .bool(result.isError)]))
        default:
            return Self.encode(.object(["error": .string("Unknown request.")]))
        }
    }

    static func encode(_ value: JSONValue) -> Data {
        ((try? JSONEncoder().encode(value)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// Reads newline-ended requests one after another and writes each answer back.
    static func readLines(_ connection: NWConnection, buffer: Data = Data(), answer: @escaping @Sendable (Data) async -> Data?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            var buffer = buffer + (data ?? Data())
            var lines: [Data] = []
            while let end = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
            }
            Task {
                for line in lines where !line.isEmpty {
                    guard let reply = await answer(Data(line)) else { continue }
                    connection.send(content: reply, completion: .contentProcessed { _ in })
                }
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    readLines(connection, buffer: buffer, answer: answer)
                }
            }
        }
    }
}

/// The MCP server's side of the bridge: asks the app over its socket.
public actor ToolBridgeClient {
    private let connection: NWConnection
    private let token: String
    private var buffer = Data()

    public init?(environment: [String: String]) {
        guard let path = environment[ToolBridge.socketVariable], let token = environment[ToolBridge.tokenVariable] else { return nil }
        connection = NWConnection(to: .unix(path: path), using: .tcp)
        self.token = token
        connection.start(queue: .global())
    }

    /// The conversation's tools, as the app lists them.
    public func tools() async throws -> [ToolSpec] {
        let reply = try await ask(.object(["token": .string(token), "op": .string("list")]))
        if let error = reply["error"]?.stringValue { throw BridgeFailure(message: error) }
        return (reply["tools"]?.arrayValue ?? []).compactMap { tool in
            guard let name = tool["name"]?.stringValue else { return nil }
            return ToolSpec(name: name, description: tool["description"]?.stringValue ?? "", inputSchema: tool["inputSchema"] ?? .object([:]), risk: .read)
        }
    }

    public func call(_ name: String, arguments: JSONValue) async throws -> ToolResult {
        let reply = try await ask(.object(["token": .string(token), "op": .string("call"), "name": .string(name), "arguments": arguments]))
        if let error = reply["error"]?.stringValue { return ToolResult(error, isError: true) }
        return ToolResult(reply["content"]?.stringValue ?? "", isError: reply["isError"] == .bool(true))
    }

    private func ask(_ request: JSONValue) async throws -> JSONValue {
        let data = ToolBridge.encode(request)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                buffer = Data(buffer[buffer.index(after: end)...])
                return try JSONDecoder().decode(JSONValue.self, from: Data(line))
            }
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if isComplete { continuation.resume(throwing: BridgeFailure(message: "AI Studio closed the connection.")) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            buffer += chunk
        }
    }

    public func close() {
        connection.cancel()
    }
}

public struct BridgeFailure: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}
