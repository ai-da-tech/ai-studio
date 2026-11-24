import Foundation

/// A byte stream to a program that speaks a protocol — a debug adapter, an ACP agent — over its standard
/// input and output, or over a TCP connection.
public protocol ByteChannel: Sendable {
    /// Bytes from the program; ends when it goes away.
    var incoming: AsyncStream<Data> { get }
    /// What the program writes to its standard error, for a console or a log.
    var diagnostics: AsyncStream<String> { get }
    func send(_ data: Data) throws
    func close()
}

/// The standard input and output of a program, here or through `ssh` or `sbx exec`.
public final class ProcessChannel: ByteChannel {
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
