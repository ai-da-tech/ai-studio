import AgentKit
import Environments
import Foundation

/// A JSON-RPC 2.0 connection to an ACP agent over its standard input and output: one message per line.
/// Requests are matched to responses by id; the agent's notifications come as a stream, and its own requests
/// (files, terminals, permission) are answered by `handler`.
public actor ACPConnection {
    public struct Notification: Sendable, Equatable {
        public let method: String
        public let params: JSONValue
    }

    /// An error the agent returned, with its JSON-RPC code.
    public struct RemoteError: LocalizedError, Equatable {
        public let code: Int
        public let message: String
        public var errorDescription: String? { message }
        /// -32000, or words that say so: the agent wants the client to authenticate first. Agents differ in the code
        /// they use (Kiro answers with others), so the message counts too.
        public var needsAuthentication: Bool {
            if code == -32000 { return true }
            let text = message.lowercased()
            return ["log in", "login", "logged in", "sign in", "signed in", "authenticat", "unauthorized", "not authorized", "credentials"]
                .contains { text.contains($0) }
        }
    }

    /// Answers a request from the agent; a thrown `RemoteError` goes back as is, any other error as -32603.
    public typealias Handler = @Sendable (String, JSONValue) async throws -> JSONValue

    public nonisolated let notifications: AsyncStream<Notification>
    /// What the agent process writes to standard error.
    public nonisolated var diagnostics: AsyncStream<String> { channel.diagnostics }
    private let sink: AsyncStream<Notification>.Continuation
    private let channel: any ByteChannel
    private var handler: Handler = { method, _ in throw RemoteError(code: -32601, message: "Method not found: \(method)") }
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<(JSONValue, Int), any Error>] = [:]
    /// Notifications put on the stream so far.
    private(set) var notified = 0
    private var buffer = Data()
    private var ended = false

    public init(channel: any ByteChannel) {
        self.channel = channel
        (notifications, sink) = AsyncStream.makeStream(of: Notification.self)
        Task { await self.read() }
    }

    public func setHandler(_ handler: @escaping Handler) {
        self.handler = handler
    }

    public func request(_ method: String, _ params: JSONValue = .object([:])) async throws -> JSONValue {
        try await counted(method, params).result
    }

    /// A request's result, and how many notifications came before it: those the agent sent while it worked, which
    /// whoever reads the stream should have handled before taking the request as done.
    public func counted(_ method: String, _ params: JSONValue = .object([:])) async throws -> (result: JSONValue, notifications: Int) {
        guard !ended else { throw RemoteError(code: -32099, message: "The agent has exited.") }
        nextID += 1
        let id = nextID
        try write(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params])
        let (result, count) = try await withCheckedThrowingContinuation { waiting[id] = $0 }
        return (result, count)
    }

    public func notify(_ method: String, _ params: JSONValue = .object([:])) throws {
        try write(["jsonrpc": .string("2.0"), "method": .string(method), "params": params])
    }

    public nonisolated func close() {
        channel.close()
    }

    private func write(_ message: [String: JSONValue]) throws {
        // JSON-RPC over ACP's stdio: compact JSON, a newline after each message.
        var data = try JSONEncoder().encode(JSONValue.object(message))
        data.append(0x0A)
        try channel.send(data)
    }

    private func read() async {
        for await chunk in channel.incoming {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                // Anything that isn't a JSON object, such as a line a login shell printed, is skipped.
                guard let message = JSONValue.agentObject(from: line) else { continue }
                await handle(message)
            }
        }
        ended = true
        for (_, continuation) in waiting {
            continuation.resume(throwing: RemoteError(code: -32099, message: "The agent has exited."))
        }
        waiting = [:]
        sink.finish()
    }

    private func handle(_ message: JSONValue) async {
        let method = message["method"]?.stringValue
        let id = message["id"]
        switch (method, id) {
        case (let method?, let id?) where id != .null:
            // The agent asks; the answer may take a while (a permission), so other messages go on meanwhile.
            let params = message["params"] ?? .null
            let handler = handler
            Task {
                do {
                    let result = try await handler(method, params)
                    try? self.write(["jsonrpc": .string("2.0"), "id": id, "result": result])
                } catch let error as RemoteError {
                    try? self.write(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(error.code)), "message": .string(error.message)])])
                } catch {
                    try? self.write(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32603), "message": .string(error.localizedDescription)])])
                }
            }
        case (let method?, _):
            notified += 1
            sink.yield(Notification(method: method, params: message["params"] ?? .null))
        case (nil, let id?):
            guard let number = id.intValue, let continuation = waiting.removeValue(forKey: number) else { return }
            if let error = message["error"] {
                continuation.resume(throwing: RemoteError(
                    code: error["code"]?.intValue ?? -32603,
                    message: error["message"]?.stringValue ?? "The agent returned an error."
                ))
            } else {
                continuation.resume(returning: (message["result"] ?? .null, notified))
            }
        default:
            break
        }
    }
}

extension JSONValue {
    /// Ignore shell diagnostics while allowing JSON whitespace before the opening brace.
    static func agentObject(from line: Data) -> JSONValue? {
        let start = line.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
        guard start.first == UInt8(ascii: "{") else { return nil }
        return try? JSONValue(json: line)
    }
}
