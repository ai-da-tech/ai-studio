import AgentKit
import Foundation

/// One server-sent event: its `event:` name, if any, and its `data:` payload.
public struct ServerSentEvent: Sendable, Equatable {
    public let name: String?
    public let data: String

    public init(name: String?, data: String) {
        self.name = name
        self.data = data
    }
}

/// Turns SSE lines into events. Both the Claude API and OpenAI-compatible servers send each event's
/// data on one line, so an event is complete at its `data:` line; blank lines are not needed to split them,
/// which matters because `URLSession`'s line sequence drops them.
struct SSELineParser {
    private var name: String?

    mutating func consume(_ line: Substring) -> ServerSentEvent? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        var data = line.dropFirst(5)
        if data.first == " " { data = data.dropFirst() }
        defer { name = nil }
        return ServerSentEvent(name: name, data: String(data))
    }
}

public enum ProviderError: Error, Equatable, LocalizedError {
    /// The server answered with an HTTP error before streaming, with how long it asked to wait, if it did.
    case http(status: Int, message: String, retryAfter: TimeInterval? = nil)
    /// The provider reported an error inside the stream.
    case api(type: String, message: String)
    /// The stream held something that is not what the provider documents.
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .http(let status, let message, _): "HTTP \(status): \(message)"
        case .api(let type, let message): "\(type): \(message)"
        case .invalidResponse(let detail): "Unexpected response: \(detail)"
        }
    }
}

extension ProviderError: TransientError {
    /// Rate limits, overload and server errors pass; a bad request, a wrong key or a missing model don't.
    public var isTransient: Bool {
        switch self {
        case .http(let status, _, _): [408, 409, 425, 429, 500, 502, 503, 504, 529].contains(status)
        case .api(let type, _): ["overloaded_error", "rate_limit_error", "api_error", "timeout_error", "server_error",
                                 "rate_limit_exceeded"].contains(type)
        case .invalidResponse: false
        }
    }

    public var retryAfter: TimeInterval? {
        if case .http(_, _, let after) = self { after } else { nil }
    }
}

enum ServerSentEvents {
    /// Sends `request` and streams its events. HTTP errors become `ProviderError.http` with the server's message.
    static func stream(_ request: URLRequest, session: URLSession) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count > 16_384 { break }
                        }
                        let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
                        throw ProviderError.http(status: status, message: errorMessage(in: body), retryAfter: after)
                    }
                    var parser = SSELineParser()
                    for try await line in bytes.lines {
                        if let event = parser.consume(Substring(line)) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The `error.message` both API families put in their error bodies, or the body itself.
    static func errorMessage(in body: Data) -> String {
        if let json = try? JSONValue(json: body), let message = json["error"]?["message"]?.stringValue {
            return message
        }
        return String(decoding: body, as: UTF8.self)
    }
}
