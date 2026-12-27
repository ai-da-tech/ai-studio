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
    public let id = UUID()
    private let stopping = Mutex(false)
    /// `Process` is not `Sendable`; the box is only read and signalled from here.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
    }

    public let events: AsyncStream<RunEvent>
    private let box: ProcessBox
    private let continuation: AsyncStream<RunEvent>.Continuation

    /// Starts `executable` at once; its output and end come through `events`.
    /// Ends the command where the local process can't reach it, as inside a sandbox.
    private let remoteStop: (@Sendable () async -> Void)?

    init(
        executable: String, arguments: [String], directory: URL? = nil, environment: [String: String]? = nil,
        remoteStop: (@Sendable () async -> Void)? = nil
    ) {
        self.remoteStop = remoteStop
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
        // A callback may already be reading when the termination handler detaches it.
        // Consume, decode and publish under the same lock as the final drain.
        let decoder = Mutex<OutputDecoder?>(OutputDecoder())
        // Non-blocking, so the final drain returns even while a grandchild still holds the pipe open.
        let readFD = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)
        pipe.fileHandleForReading.readabilityHandler = { _ in
            decoder.withLock { state in
                guard state != nil else { return }
                let chunk = Self.readAvailable(readFD)
                if !chunk.isEmpty, let text = state?.decode(chunk) {
                    continuation.yield(.output(text))
                }
            }
        }
        process.terminationHandler = { [id] finished in
            ChannelRegistry.remove(id)
            pipe.fileHandleForReading.readabilityHandler = nil
            decoder.withLock { state in
                let rest = Self.readAvailable(readFD)
                if let text = state?.decode(rest, final: true) { continuation.yield(.output(text)) }
                state = nil
                continuation.yield(.exited(finished.terminationStatus))
                continuation.finish()
            }
        }
        do {
            try process.run()
            ChannelRegistry.register(self, process: process, label: URL(filePath: executable).lastPathComponent)
            if !process.isRunning { ChannelRegistry.remove(id) }
        } catch {
            process.terminationHandler = nil
            pipe.fileHandleForReading.readabilityHandler = nil
            continuation.yield(.failed(error.localizedDescription))
            continuation.finish()
        }
    }

    /// Reads what is in a non-blocking descriptor now, without waiting for its end.
    static func readAvailable(_ fd: Int32) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 { result.append(contentsOf: buffer.prefix(count)) } else { break }
        }
        return result
    }

    /// A command that couldn't start, for a host that can't run one.
    init(failure: String) {
        remoteStop = nil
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
        guard process.isRunning, stopping.withLock({ value in
            defer { value = true }
            return !value
        }) else { return }
        if let remoteStop { Task { await remoteStop() } }
        let pid = process.processIdentifier
        // `Process` starts the child in a process group of its own.
        let grouped = getpgid(pid) == pid
        if grouped { kill(-pid, SIGTERM) } else { process.terminate() }
        let box = box
        Task {
            try? await Task.sleep(for: .seconds(2))
            // The leader may be gone while others in its group ignored SIGTERM.
            if grouped { kill(-pid, SIGKILL) }
            if box.process.isRunning { kill(pid, SIGKILL) }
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
            // A terminal's CRLF can straddle two reads. Flush a lone CR at EOF.
            if pending.last == 0x0D { end -= 1 }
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
        // Ending `sbx exec` leaves the command running inside, so it notes its process, the leader of its
        // group, and Stop signals that group through a second exec.
        let pidFile = "/tmp/ais-run-\(UUID().uuidString.prefix(12)).pid"
        let name = name
        return RunningCommand(
            executable: executable,
            // `-i`, not `-t`: without a terminal on this side, sbx 0.54 holds a `-t` exec's output back and gives
            // up after 30 s ("inspect exec: context deadline exceeded"). Python prints at once all the same.
            arguments: ["--no-input", "exec", "-i", name, "sh", "-lc", Shell.toolPath + "export PYTHONUNBUFFERED=1; echo $$ > \(pidFile) && cd \(Shell.quote(folder)) && \(script)"],
            environment: ["PATH": ProcessRunner.toolPath],
            remoteStop: {
                // dash's kill builtin rejects "--". A negative PID after the signal addresses the group.
                let kill = """
                p=$(cat \(pidFile) 2>/dev/null) || exit 0
                rm -f \(pidFile)
                case "$p" in ''|*[!0-9]*) exit 1 ;; esac
                [ "$p" -gt 1 ] || exit 1
                kill -TERM "-$p" 2>/dev/null || { kill -TERM "$p"; exit; }
                sleep 2
                kill -KILL "-$p" 2>/dev/null || true
                """
                _ = try? await DockerSandboxes.run(["exec", name, "sh", "-c", kill], timeout: .seconds(30))
            }
        )
    }
}

/// A program to start with its standard input and output to itself, for one that speaks a protocol over them,
/// such as a debug adapter; or a tunnel to a port on the host.
public struct ProcessLaunch: Sendable, Equatable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let directory: String?

    public init(executable: String, arguments: [String], environment: [String: String] = [:], directory: String? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
    }
}

extension LocalHost {
    /// A login shell, for the user's PATH; the protocol's reader skips anything a profile prints first.
    public func launch(_ command: String, in folder: String) -> ProcessLaunch {
        ProcessLaunch(executable: "/bin/zsh", arguments: ["-l", "-c", "exec " + command], environment: ["PATH": ProcessRunner.toolPath], directory: folder)
    }

    /// A port on this Mac is reached directly.
    public func tunnel(to address: String, port: Int) -> ProcessLaunch? { nil }
}

extension SSHHost {
    public func launch(_ command: String, in folder: String) -> ProcessLaunch {
        // `-T`: no terminal, so the bytes pass unchanged; the program ends when its input closes.
        ProcessLaunch(executable: "/usr/bin/ssh", arguments: ["-T"] + arguments(for: "cd \(Shell.quote(folder)) && exec \(command)"), environment: environment)
    }

    /// A relay run on the host connects to `address:port`, so `127.0.0.1` is the host itself. Not `ssh -W`:
    /// servers often turn TCP forwarding off.
    public func tunnel(to address: String, port: Int) -> ProcessLaunch? {
        launch(Relay.command(address: address, port: port), in: ".")
    }
}

extension SandboxHost {
    public func launch(_ command: String, in folder: String) -> ProcessLaunch {
        ProcessLaunch(
            executable: DockerSandboxes.executable ?? "sbx",
            arguments: ["--no-input", "exec", "-i", name, "sh", "-lc", Shell.toolPath + "cd \(Shell.quote(folder)) && exec \(command)"],
            environment: ["PATH": ProcessRunner.toolPath]
        )
    }

    /// Through a relay inside the sandbox.
    public func tunnel(to address: String, port: Int) -> ProcessLaunch? {
        launch(Relay.command(address: address, port: port), in: "/")
    }
}

/// A TCP relay over standard input and output, for the remote end of a tunnel: Python where there is one
/// (it ends when either side closes), else `nc`.
enum Relay {
    static let python = """
    import os, socket, sys, threading
    s = socket.create_connection((sys.argv[1], int(sys.argv[2])))
    def back():
        while True:
            d = s.recv(65536)
            if not d: os._exit(0)
            os.write(1, d)
    threading.Thread(target=back, daemon=True).start()
    while True:
        d = os.read(0, 65536)
        if not d: os._exit(0)
        s.sendall(d)
    """

    static func command(address: String, port: Int) -> String {
        let python = "python3 -c \(Shell.quote(python)) \(Shell.quote(address)) \(port)"
        return "sh -c \(Shell.quote("if command -v python3 >/dev/null 2>&1; then exec \(python); else exec nc \(Shell.quote(address)) \(port); fi"))"
    }
}
