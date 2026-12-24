import Foundation
import Synchronization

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
        /// Whether the input is closed. Writing to a closed FileHandle raises an Objective-C exception, which no
        /// `catch` takes: a stopped agent's cancel arriving after the close took the whole app down (2026-12-15).
        let closed = Mutex(false)
        /// Held while a write is under way, which can hang when the program doesn't read.
        let writing = NSLock()
    }

    public let incoming: AsyncStream<Data>
    public let diagnostics: AsyncStream<String>
    private let box = Box()

    public let id = UUID()
    public init(_ launch: ProcessLaunch, label: String? = nil) throws {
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
        // A write to a program that has gone fails with an error instead of raising SIGPIPE.
        _ = fcntl(box.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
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
        process.terminationHandler = { [id] _ in
            ChannelRegistry.remove(id)
            // Readers end on their own at end of file; this covers a program whose children keep the pipes.
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                sink.finish()
                errors.finish()
            }
        }
        try process.run()
        ChannelRegistry.register(self, process: process, label: label ?? URL(filePath: launch.executable).lastPathComponent)
        if !process.isRunning { ChannelRegistry.remove(id) }
    }

    public func send(_ data: Data) throws {
        box.writing.lock()
        defer { box.writing.unlock() }
        guard !box.closed.withLock({ $0 }) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The program's input is closed."]) }
        try box.input.fileHandleForWriting.write(contentsOf: data)
    }

    /// Closes the program's input and ends it with everything it started: an adapter's `flutter run`, the dart
    /// servers and the browser under it would otherwise outlive it, running and holding memory. They are asked to
    /// end first, as Flutter cleans up on SIGTERM, and killed if they are still there a few seconds later.
    public func close() {
        let first = box.closed.withLock { closed in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard first else { return }
        // Take the tree before EOF can detach the children from their parent.
        ProcessTree.end(box.process)
        // A write stuck on a full pipe ends when the program dies; close the handle after it, off this thread.
        let box = box
        DispatchQueue.global().async {
            box.writing.lock()
            defer { box.writing.unlock() }
            try? box.input.fileHandleForWriting.close()
        }
    }

    deinit { close() }
}

/// The processes a program started, and theirs.
public enum ProcessTree {
    /// Ends the program and everything it started: SIGTERM to them all, then SIGKILL to what is left a few seconds
    /// later. `dart devtools` starts a tooling daemon of its own, which a plain `terminate()` leaves running.
    public static func end(_ process: Process) {
        guard process.isRunning, let stamp = identity(process.processIdentifier) else { return }
        let tree = descendants(of: process.processIdentifier).compactMap { pid in
            identity(pid).map { (pid, $0) }
        }
        if process.isRunning, identity(process.processIdentifier) == stamp { process.terminate() }
        for (pid, stamp) in tree where identity(pid) == stamp { kill(pid, SIGTERM) }
        Task.detached {
            try? await Task.sleep(for: .seconds(3))
            if process.isRunning, identity(process.processIdentifier) == stamp { kill(process.processIdentifier, SIGKILL) }
            for (pid, stamp) in tree where identity(pid) == stamp { kill(pid, SIGKILL) }
        }
    }

    public static func descendants(of pid: pid_t) -> [pid_t] {
        var found: [pid_t] = []
        var queue = [pid]
        while let parent = queue.popLast() {
            for child in children(of: parent) where !found.contains(child) {
                found.append(child)
                queue.append(child)
            }
        }
        return found
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 256)
        let count = buffer.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return Array(buffer.prefix(Int(count))).filter { $0 > 0 }
    }

    /// Whether the process is still there and not a zombie waiting for its parent.
    public static func isAlive(_ pid: pid_t) -> Bool {
        identity(pid) != nil
    }

    /// A pid can be reused during the grace period. Only signal the original process.
    private static func identity(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard size == Int32(MemoryLayout<proc_bsdinfo>.size), info.pbi_status != UInt32(SZOMB) else { return nil }
        return UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
    }
}
