import Environments
import Foundation
import Network
import Synchronization

/// A byte stream to a debug adapter: its standard input and output, or a TCP connection.
public protocol DAPChannel: Sendable {
    /// Bytes from the adapter; ends when the adapter goes away.
    var incoming: AsyncStream<Data> { get }
    /// What the adapter process writes to its standard error, for the debug console.
    var diagnostics: AsyncStream<String> { get }
    func send(_ data: Data) throws
    func close()
}

/// The standard input and output of a program, here or through `ssh` or `sbx exec`.
public final class ProcessChannel: DAPChannel {
    private final class Box: @unchecked Sendable {
        let process = Process()
        let input = Pipe()
    }

    public let incoming: AsyncStream<Data>
    public let diagnostics: AsyncStream<String>
    private let box = Box()

    public init(_ launch: ProcessLaunch) throws {
        let (incoming, sink) = AsyncStream.makeStream(of: Data.self)
        let (diagnostics, errors) = AsyncStream.makeStream(of: String.self)
        self.incoming = incoming
        self.diagnostics = diagnostics
        let process = box.process
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        if let directory = launch.directory { process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory) }
        process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { _, new in new }
        let output = Pipe()
        let error = Pipe()
        process.standardInput = box.input
        process.standardOutput = output
        process.standardError = error
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; sink.finish() } else { sink.yield(data) }
        }
        error.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; errors.finish() } else { errors.yield(String(decoding: data, as: UTF8.self)) }
        }
        process.terminationHandler = { _ in
            // Readers end on their own at end of file; this covers a program whose children keep the pipes.
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                sink.finish()
                errors.finish()
            }
        }
        try process.run()
    }

    public func send(_ data: Data) throws {
        try box.input.fileHandleForWriting.write(contentsOf: data)
    }

    public func close() {
        try? box.input.fileHandleForWriting.close()
        let process = box.process
        if process.isRunning { process.terminate() }
    }
}

/// A TCP connection to an adapter listening on this Mac.
public final class SocketChannel: DAPChannel {
    public let incoming: AsyncStream<Data>
    public let diagnostics: AsyncStream<String>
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
        (diagnostics, _) = AsyncStream.makeStream(of: String.self)
        let once = Mutex(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { state in
                func resume(_ result: Result<Void, any Error>) {
                    guard once.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                switch state {
                case .ready: resume(.success(()))
                case .failed(let error): resume(.failure(error)); sink.finish()
                case .waiting(let error): resume(.failure(error)); connection.cancel()
                case .cancelled: resume(.failure(DAPError("The connection was closed."))); sink.finish()
                default: break
                }
            }
            connection.start(queue: .global())
        }
        @Sendable func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let data, !data.isEmpty { sink.yield(data) }
                if complete || error != nil { sink.finish() } else { receive() }
            }
        }
        receive()
    }

    public func send(_ data: Data) throws {
        connection.send(content: data, completion: .idempotent)
    }

    public func close() {
        connection.cancel()
    }
}

public struct DAPError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
