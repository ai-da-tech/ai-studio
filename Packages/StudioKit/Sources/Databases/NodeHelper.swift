import Foundation
import MCPKit

/// A helper script run by Node — such as the MongoDB one, the core of the user's mongo-compass extension — that
/// answers requests a line each: `{"id", "method", "params"}` in, `{"id", "result" | "error"}` out.
public actor NodeHelper {
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var buffer = Data()
    private var stderrTail = ""
    private var isStopped = false

    /// Starts `script` with the Node found on the tools' PATH.
    public init(script: URL) throws {
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["node", script.path(percentEncoded: false)]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Pipes are read as data arrives; the stream ends when the helper closes its output.
        let outputs = Self.stream(of: output.fileHandleForReading)
        let errorOutputs = Self.stream(of: errors.fileHandleForReading)
        Task { [weak self] in
            for await chunk in outputs { await self?.received(chunk) }
            await self?.ended()
        }
        Task { [weak self] in
            for await chunk in errorOutputs { await self?.receivedError(chunk) }
        }
    }

    private static func stream(of handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { continuation in
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
    }

    /// Calls `method` and decodes its result.
    public func call<Result: Decodable>(_ method: String, _ params: [String: HelperValue] = [:], as type: Result.Type = Result.self) async throws -> Result {
        let data = try await callRaw(method, params)
        do {
            return try JSONDecoder().decode(Result.self, from: data)
        } catch {
            throw Failure(message: "The helper's answer to \(method) wasn't understood: \(error.localizedDescription)")
        }
    }

    /// Calls `method`; its result as JSON. Cancelling the task cancels the request in the helper.
    public func callRaw(_ method: String, _ params: [String: HelperValue] = [:]) async throws -> Data {
        guard !isStopped else { throw Failure(message: stopReason) }
        nextID += 1
        let id = nextID
        let request: [String: HelperValue] = ["id": .number(Double(id)), "method": .string(method), "params": .object(params)]
        let line = try JSONEncoder().encode(request) + Data("\n".utf8)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting[id] = continuation
                do {
                    try input.fileHandleForWriting.write(contentsOf: line)
                } catch {
                    waiting[id] = nil
                    continuation.resume(throwing: Failure(message: stopReason))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// A helper nobody holds any more — its page or project closed without `stop` — doesn't outlive it.
    deinit {
        if process.isRunning { process.terminate() }
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    private func cancel(_ id: Int) {
        let request: [String: HelperValue] = ["method": .string("cancel"), "params": .object(["id": .number(Double(id))])]
        if let line = try? JSONEncoder().encode(request) { try? input.fileHandleForWriting.write(contentsOf: line + Data("\n".utf8)) }
    }

    private func received(_ chunk: Data) {
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[(newline + 1)...])
            answer(Data(line))
        }
    }

    private struct Reply: Decodable {
        struct Problem: Decodable { let message: String }
        let id: Int
        let error: Problem?
    }

    private func answer(_ line: Data) {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line), let continuation = waiting.removeValue(forKey: reply.id) else { return }
        if let error = reply.error {
            continuation.resume(throwing: Failure(message: error.message))
            return
        }
        // The result, cut out of the reply as it was written.
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let result = object["result"],
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
        else {
            continuation.resume(returning: Data("null".utf8))
            return
        }
        continuation.resume(returning: data)
    }

    private func receivedError(_ chunk: Data) {
        stderrTail = String((stderrTail + String(decoding: chunk, as: UTF8.self)).suffix(2_000))
    }

    private func ended() {
        isStopped = true
        let reason = stopReason
        for continuation in waiting.values { continuation.resume(throwing: Failure(message: reason)) }
        waiting = [:]
    }

    private var stopReason: String {
        let last = stderrTail.split(separator: "\n").last(where: { !$0.contains(" INFO ") }).map(String.init) ?? ""
        return last.isEmpty ? "The database helper stopped." : "The database helper stopped: \(last)"
    }
}

/// A request's parameters: what JSON can carry.
public indirect enum HelperValue: Encodable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: HelperValue])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): if value == value.rounded() { try container.encode(Int(value)) } else { try container.encode(value) }
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
