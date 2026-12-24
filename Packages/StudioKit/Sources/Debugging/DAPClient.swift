import AgentKit
import Foundation

/// Something the adapter announced: a stop, output, the end of the program.
public struct DAPEvent: Sendable, Equatable {
    public let name: String
    public let body: JSONValue
}

/// The client side of the Debug Adapter Protocol over a channel: numbered requests matched to their responses,
/// events as a stream, and the adapter's own requests answered by `reverse`.
public actor DAPClient {
    public nonisolated let events: AsyncStream<DAPEvent>
    private let eventSink: AsyncStream<DAPEvent>.Continuation
    private let channel: any DAPChannel
    private var framer = DAPFramer()
    private var seq = 0
    private var arrived: [Int: Result<JSONValue, any Error>] = [:]
    private var waiting: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var ended = false
    /// Answers a request from the adapter, such as `runInTerminal`; nil declines it.
    private let reverse: @Sendable (String, JSONValue) async -> JSONValue?

    public init(channel: any DAPChannel, reverse: @escaping @Sendable (String, JSONValue) async -> JSONValue? = { _, _ in nil }) {
        self.channel = channel
        self.reverse = reverse
        (events, eventSink) = AsyncStream.makeStream(of: DAPEvent.self)
        Task { await self.read() }
    }

    private func read() async {
        for await chunk in channel.incoming {
            for message in framer.append(chunk) { await handle(message) }
        }
        ended = true
        for (_, continuation) in waiting { continuation.resume(throwing: DAPError("The debug adapter ended.")) }
        waiting = [:]
        eventSink.finish()
    }

    /// Sends a request and waits for its response's body.
    @discardableResult
    /// Sends a request and waits for its response's body, at most `timeout`: an adapter that doesn't answer
    /// mustn't hold the session forever.
    public func request(_ command: String, _ arguments: JSONValue = .object([:]), timeout: Duration = .seconds(30)) async throws -> JSONValue {
        let number = try send(command, arguments)
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.expire(number, command: command)
        }
        defer { timer.cancel() }
        return try await response(to: number)
    }

    private func expire(_ number: Int, command: String) {
        waiting.removeValue(forKey: number)?.resume(throwing: DAPError("The debug adapter didn’t answer “\(command)”."))
    }

    /// Sends a request without waiting; `response(to:)` waits later. Some adapters answer `launch` only after
    /// the configuration is done.
    public func send(_ command: String, _ arguments: JSONValue = .object([:])) throws -> Int {
        guard !ended else { throw DAPError("The debug adapter ended.") }
        seq += 1
        try write(["seq": .number(Double(seq)), "type": .string("request"), "command": .string(command), "arguments": arguments])
        return seq
    }

    public func response(to number: Int) async throws -> JSONValue {
        if let result = arrived.removeValue(forKey: number) { return try result.get() }
        guard !ended else { throw DAPError("The debug adapter ended.") }
        return try await withCheckedThrowingContinuation { waiting[number] = $0 }
    }

    public nonisolated func close() {
        channel.close()
    }

    private func write(_ message: [String: JSONValue]) throws {
        let body = try JSONEncoder().encode(JSONValue.object(message))
        if ProcessInfo.processInfo.environment["STUDIO_DAP_TRACE"] != nil { FileHandle.standardError.write(Data("TRACE \(ObjectIdentifier(self).hashValue % 1000) -> ".utf8) + body.prefix(600) + Data("\n".utf8)) }
        try channel.send(Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body)
    }

    private func handle(_ message: JSONValue) async {
        if ProcessInfo.processInfo.environment["STUDIO_DAP_TRACE"] != nil, let body = try? JSONEncoder().encode(message) { FileHandle.standardError.write(Data("TRACE \(ObjectIdentifier(self).hashValue % 1000) <- ".utf8) + body.prefix(600) + Data("\n".utf8)) }
        switch message["type"]?.stringValue {
        case "response":
            guard let number = message["request_seq"]?.intValue else { return }
            let result: Result<JSONValue, any Error> = message["success"] == .bool(true)
                ? .success(message["body"] ?? .null)
                : .failure(DAPError(Self.errorText(message)))
            if let continuation = waiting.removeValue(forKey: number) {
                continuation.resume(with: result)
            } else {
                arrived[number] = result
            }
        case "event":
            eventSink.yield(DAPEvent(name: message["event"]?.stringValue ?? "", body: message["body"] ?? .null))
        case "request":
            let command = message["command"]?.stringValue ?? ""
            let answer = await reverse(command, message["arguments"] ?? .null)
            seq += 1
            var response: [String: JSONValue] = [
                "seq": .number(Double(seq)), "type": .string("response"), "request_seq": message["seq"] ?? .null,
                "command": .string(command), "success": .bool(answer != nil),
            ]
            if let answer { response["body"] = answer } else { response["message"] = .string("Not supported by AI Studio.") }
            try? write(response)
        default:
            break
        }
    }

    /// The adapter's message for a failed request, with its `{name}` placeholders filled from `variables`.
    static func errorText(_ message: JSONValue) -> String {
        if let error = message["body"]?["error"], var format = error["format"]?.stringValue {
            for (key, value) in error["variables"]?.objectValue ?? [:] {
                format = format.replacingOccurrences(of: "{\(key)}", with: value.stringValue ?? "")
            }
            return format
        }
        return message["message"]?.stringValue ?? "The request failed."
    }
}

/// Splits the adapter's bytes into messages: `Content-Length: n` headers, a blank line, n bytes of JSON.
/// Anything before a header, such as a line a login shell printed, is skipped.
struct DAPFramer {
    private var buffer = Data()

    mutating func append(_ data: Data) -> [JSONValue] {
        buffer.append(data)
        var messages: [JSONValue] = []
        let separator = Data("\r\n\r\n".utf8)
        let marker = Data("Content-Length:".utf8)
        // A verbose adapter may deliver thousands of events in one read. Advance a cursor
        // and compact once, instead of copying the entire remaining batch for each event.
        var cursor = buffer.startIndex
        while cursor < buffer.endIndex {
            guard let start = buffer.range(of: marker, in: cursor..<buffer.endIndex) else {
                // Keep a tail that could be the start of a header.
                cursor = max(cursor, buffer.endIndex - marker.count)
                break
            }
            cursor = start.lowerBound
            guard let end = buffer.range(of: separator, in: start.lowerBound..<buffer.endIndex) else { break }
            let header = String(decoding: buffer[start.upperBound..<end.lowerBound], as: UTF8.self)
            // The first header line; others such as Content-Type follow. ("\r\n" is one Character in Swift, so the
            // line is cut on the string, not on "\r".)
            let digits = (header.components(separatedBy: "\r\n").first ?? "").trimmingCharacters(in: .whitespaces)
            guard let length = Int(digits), length >= 0 else {
                cursor = end.upperBound
                continue
            }
            guard buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length else { break }
            let bodyEnd = buffer.index(end.upperBound, offsetBy: length)
            if let message = try? JSONValue(json: Data(buffer[end.upperBound..<bodyEnd])) { messages.append(message) }
            cursor = bodyEnd
        }
        if cursor == buffer.endIndex { buffer.removeAll(keepingCapacity: buffer.count < 1_000_000) }
        else if cursor > buffer.startIndex { buffer = Data(buffer[cursor...]) }
        return messages
    }
}
