import AgentKit
import Environments
import Foundation

public struct LSPError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// JSON-RPC 2.0 over a language server's standard input and output, framed by `Content-Length` headers:
/// requests matched to responses, notifications as a stream, and the server's own requests answered with what
/// an editor that keeps no settings says.
public actor LSPConnection {
    private let channel: any ByteChannel
    private var framer = LSPFramer()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var closed = false
    /// Answers the server's `workspace/applyEdit`, as a code action's command asks: true when the edit was made.
    private var applyEdit: (@Sendable (JSONValue) async -> Bool)?

    public func onApplyEdit(_ handler: @escaping @Sendable (JSONValue) async -> Bool) {
        applyEdit = handler
    }

    /// What `workspace/configuration` answers for each item asked: the server's settings, or null.
    private var settings: @Sendable (JSONValue) -> JSONValue = { _ in .null }

    public func onConfiguration(_ handler: @escaping @Sendable (JSONValue) -> JSONValue) {
        settings = handler
    }

    /// Notifications from the server: `textDocument/publishDiagnostics`, `window/logMessage`…
    public nonisolated let notifications: AsyncStream<(method: String, params: JSONValue)>
    private let sink: AsyncStream<(method: String, params: JSONValue)>.Continuation

    public init(channel: any ByteChannel) {
        self.channel = channel
        (notifications, sink) = AsyncStream.makeStream(of: (method: String, params: JSONValue).self)
        Task { await self.read() }
    }

    private func read() async {
        for await data in channel.incoming {
            for message in framer.append(data) { receive(message) }
        }
        closed = true
        for continuation in pending.values { continuation.resume(throwing: LSPError("The language server stopped.")) }
        pending = [:]
        sink.finish()
    }

    private func receive(_ message: JSONValue) {
        // `STUDIO_LSP_TRACE=1` prints what the server says, for finding out how a server behaves.
        if ProcessInfo.processInfo.environment["STUDIO_LSP_TRACE"] != nil, let body = try? JSONEncoder().encode(message) {
            FileHandle.standardError.write(Data("LSP <- ".utf8) + body.prefix(400) + Data("\n".utf8))
        }
        let id = message["id"]?.intValue
        if let method = message["method"]?.stringValue {
            if let id, method == "workspace/applyEdit" {
                let edit = message["params"]?["edit"] ?? .null
                let handler = applyEdit
                Task {
                    let applied = await handler?(edit) ?? false
                    self.write(.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "result": .object(["applied": .bool(applied)])]))
                }
                return
            }
            if let id {
                // The server asks: settings, progress tokens, registrations — answered so it goes on.
                let result: JSONValue = switch method {
                case "workspace/configuration": .array((message["params"]?["items"]?.arrayValue ?? []).map(settings))
                case "workspace/workspaceFolders": .array([])
                default: .null
                }
                write(.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "result": result]))
                // Asking for problems again is the editor's to do; it hears of it as a notification.
                if method == "workspace/diagnostic/refresh" { sink.yield((method: method, params: .null)) }
            } else {
                sink.yield((method: method, params: message["params"] ?? .null))
            }
            return
        }
        guard let id, let continuation = pending.removeValue(forKey: id) else { return }
        if let error = message["error"] {
            continuation.resume(throwing: LSPError(error["message"]?.stringValue ?? "The language server refused the request."))
        } else {
            continuation.resume(returning: message["result"] ?? .null)
        }
    }

    public func request(_ method: String, _ params: JSONValue, timeout: Duration = .seconds(30)) async throws -> JSONValue {
        guard !closed else { throw LSPError("The language server stopped.") }
        let id = nextID
        nextID += 1
        let timer = Task {
            try await Task.sleep(for: timeout)
            self.fail(id, LSPError("The language server didn’t answer \(method) in time."))
        }
        defer { timer.cancel() }
        // A question no longer wanted — a completion overtaken by typing — is cancelled at the server too.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                write(.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params]))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard pending[id] != nil else { return }
        notify("$/cancelRequest", .object(["id": .number(Double(id))]))
        fail(id, CancellationError())
    }

    private func fail(_ id: Int, _ error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    public func notify(_ method: String, _ params: JSONValue) {
        write(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": params]))
    }

    private func write(_ message: JSONValue) {
        guard !closed, let body = try? JSONEncoder().encode(message) else { return }
        var data = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        data.append(body)
        try? channel.send(data)
    }

    public func close() {
        channel.close()
    }
}

/// Splits a byte stream into `Content-Length`-framed JSON messages, across reads.
struct LSPFramer {
    private var buffer = Data()

    mutating func append(_ data: Data) -> [JSONValue] {
        buffer.append(data)
        var messages: [JSONValue] = []
        let separator = Data("\r\n\r\n".utf8)
        while let end = buffer.range(of: separator) {
            let header = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            let length = header.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else { return nil }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }.first
            guard let length else {
                // Not a header: what a server printed before speaking the protocol.
                buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                continue
            }
            guard buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length else { break }
            let bodyEnd = buffer.index(end.upperBound, offsetBy: length)
            if let message = try? JSONValue(json: Data(buffer[end.upperBound..<bodyEnd])) { messages.append(message) }
            buffer.removeSubrange(buffer.startIndex..<bodyEnd)
        }
        return messages
    }
}
