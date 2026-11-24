import BuiltinTools
import Foundation
import Synchronization

/// What a running command says: its output as it comes, then how it ended.
public enum RunEvent: Sendable, Equatable {
    case output(String)
    /// The exit status; nil when the command couldn't be started.
    case exited(Int32)
    case failed(String)
}

/// A command started on a project's host whose output streams while it runs, such as a server or a build —
/// unlike `ProjectHost.run`, which waits for the end. Stopping it stops what it started too.
public final class RunningCommand: Sendable {
    /// `Process` is not `Sendable`; the box is only read and signalled from here.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
    }

    public let events: AsyncStream<RunEvent>
    private let box: ProcessBox
    private let continuation: AsyncStream<RunEvent>.Continuation

    /// Starts `executable` at once; its output and end come through `events`.
    init(executable: String, arguments: [String], directory: URL? = nil, environment: [String: String]? = nil) {
        let (events, continuation) = AsyncStream.makeStream(of: RunEvent.self, bufferingPolicy: .unbounded)
        self.events = events
        self.continuation = continuation
        box = ProcessBox()
        let process = box.process
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.environment = ProcessInfo.processInfo.environment.merging(environment ?? [:]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let decoder = Mutex(OutputDecoder())
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let text = decoder.withLock({ $0.decode(chunk) }) else { return }
            continuation.yield(.output(text))
        }
        process.terminationHandler = { finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            if let text = decoder.withLock({ $0.decode(rest, final: true) }) { continuation.yield(.output(text)) }
            continuation.yield(.exited(finished.terminationStatus))
            continuation.finish()
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            pipe.fileHandleForReading.readabilityHandler = nil
            continuation.yield(.failed(error.localizedDescription))
            continuation.finish()
        }
    }

    /// A command that couldn't start, for a host that can't run one.
    init(failure: String) {
        let (events, continuation) = AsyncStream.makeStream(of: RunEvent.self)
        continuation.yield(.failed(failure))
        continuation.finish()
        self.events = events
        self.continuation = continuation
        box = ProcessBox()
    }

    public var isRunning: Bool { box.process.isRunning }

    /// Asks the command and everything it started to stop, and makes them two seconds later. On this Mac that is
    /// its process group; over SSH and in a sandbox, ending the connection's terminal hangs the remote side up.
    public func stop() {
        let process = box.process
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        // `Process` starts the child in a process group of its own.
        if getpgid(pid) == pid { kill(-pid, SIGTERM) } else { process.terminate() }
        let box = box
        Task {
            try? await Task.sleep(for: .seconds(2))
            if box.process.isRunning { kill(-pid, SIGKILL); kill(pid, SIGKILL) }
        }
    }
}

/// Turns output bytes into text as they arrive: a UTF-8 character split between two reads waits for its end,
/// and a terminal's line ends (`\r\n`, from SSH's pseudo-terminal) become plain ones.
struct OutputDecoder {
    private var pending = Data()

    mutating func decode(_ chunk: Data, final: Bool = false) -> String? {
        pending.append(chunk)
        guard !pending.isEmpty else { return nil }
        var end = pending.count
        if !final {
            // Hold back the start of a character whose remaining bytes haven't come yet.
            var back = 0
            for index in pending.indices.reversed().prefix(3) {
                let byte = pending[index]
                back += 1
                if byte & 0b1100_0000 == 0b1100_0000 {
                    let length = byte >= 0b1111_0000 ? 4 : byte >= 0b1110_0000 ? 3 : 2
                    if back < length { end = index - pending.startIndex }
                    break
                }
                if byte & 0b1000_0000 == 0 { break }
            }
        }
        let ready = pending.prefix(end)
        pending = Data(pending.dropFirst(end))
        guard !ready.isEmpty else { return nil }
        return String(decoding: ready, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    }
}

extension LocalHost {
    public func start(_ script: String, in folder: String) -> RunningCommand {
        RunningCommand(
            executable: "/bin/zsh", arguments: ["-l", "-c", script],
            directory: URL(filePath: folder, directoryHint: .isDirectory),
            environment: ["PATH": ProcessRunner.toolPath]
        )
    }
}

extension SSHHost {
    public func start(_ script: String, in folder: String) -> RunningCommand {
        // `-tt`: a terminal on the host, so ending the connection hangs up the command and what it started.
        RunningCommand(executable: "/usr/bin/ssh", arguments: ["-tt"] + arguments(for: "cd \(Shell.quote(folder)) && \(script)"), environment: environment)
    }
}

extension SandboxHost {
    public func start(_ script: String, in folder: String) -> RunningCommand {
        guard let executable = DockerSandboxes.executable else {
            return RunningCommand(failure: String(localized: "Docker Sandboxes (sbx) isn’t installed on this Mac."))
        }
        return RunningCommand(
            executable: executable,
            arguments: ["--no-input", "exec", "-t", name, "sh", "-lc", "cd \(Shell.quote(folder)) && \(script)"],
            environment: ["PATH": ProcessRunner.toolPath]
        )
    }
}
