import Environments
import Foundation
import Network
import Synchronization

/// The byte stream a debug adapter speaks over.
public typealias DAPChannel = ByteChannel

/// A TCP connection to an adapter listening on this Mac.
public final class SocketChannel: ByteChannel {
    public let incoming: AsyncStream<Data>
    /// Nothing comes on it — a socket has no stderr — but it ends with the connection, so whoever reads it
    /// stops too: kept open, it held a finished debug session, its client and output, for good.
    public let diagnostics: AsyncStream<String>
    private let diagnosticsSink: AsyncStream<String>.Continuation
    private let connection: NWConnection

    /// Connects, trying again for `patience` while nothing listens yet, as with an adapter that is starting.
    public static func connect(host: String, port: Int, patience: Duration = .seconds(10)) async throws -> SocketChannel {
        let deadline = ContinuousClock.now + patience
        while true {
            do {
                return try await SocketChannel(host: host, port: port)
            } catch {
                if ContinuousClock.now > deadline { throw error }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private init(host: String, port: Int) async throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw DAPError("Bad port \(port).") }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        self.connection = connection
        let (incoming, sink) = AsyncStream.makeStream(of: Data.self)
        self.incoming = incoming
        let (diagnostics, diagnosticsSink) = AsyncStream.makeStream(of: String.self)
        self.diagnostics = diagnostics
        self.diagnosticsSink = diagnosticsSink
        let once = Mutex(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { state in
                func resume(_ result: Result<Void, any Error>) {
                    guard once.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                switch state {
                case .ready: resume(.success(()))
                case .failed(let error): resume(.failure(error)); sink.finish(); diagnosticsSink.finish()
                case .waiting(let error): resume(.failure(error)); connection.cancel()
                case .cancelled: resume(.failure(DAPError("The connection was closed."))); sink.finish(); diagnosticsSink.finish()
                default: break
                }
            }
            connection.start(queue: .global())
        }
        @Sendable func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let data, !data.isEmpty { sink.yield(data) }
                if complete || error != nil { sink.finish(); diagnosticsSink.finish() } else { receive() }
            }
        }
        receive()
    }

    public func send(_ data: Data) throws {
        connection.send(content: data, completion: .idempotent)
    }

    public func close() {
        connection.cancel()
        diagnosticsSink.finish()
    }
}

public struct DAPError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
