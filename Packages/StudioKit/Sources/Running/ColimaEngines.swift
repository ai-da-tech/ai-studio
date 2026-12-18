import BuiltinTools
import Darwin
import Foundation

/// The colima program: where it is, and running it.
public enum ColimaCLI {
    /// Where colima lives, as for the apps' other command-line tools: AI Studio's own folder, then Homebrew's.
    public static var defaultPath: String {
        URL.applicationSupportDirectory.appending(path: "AI Studio/bin").path(percentEncoded: false) + ":" + ProcessRunner.toolPath
    }

    /// colima's executable in the folders of `path`.
    public static func locate(in path: String = defaultPath) -> String? {
        path.split(separator: ":").map { "\($0)/colima" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The profile an engine's socket is of (`~/.colima/<profile>/docker.sock`); nil for other sockets.
    public static func profile(ofSocket socket: URL) -> String? {
        guard socket.path(percentEncoded: false).contains("/.colima/") else { return nil }
        return socket.deletingLastPathComponent().lastPathComponent
    }

    /// Runs `colima <arguments> --profile <profile>` with colima's own PATH to its end: its status and its output
    /// (standard output and error together), -1 when it couldn't be run. `onOutput` gets what it prints as it does.
    public static func run(_ colima: String, _ arguments: [String], profile: String, home: URL? = nil, path: String = defaultPath,
                           timeout: Duration = .seconds(3600), onOutput: (@Sendable (String) -> Void)? = nil) async -> (status: Int32, output: String, timedOut: Bool) {
        var environment = ["PATH": path]
        if let home {
            var folder = home.path(percentEncoded: false)
            if folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
            environment["COLIMA_HOME"] = folder
        }
        // Detached, so that what ends the caller doesn't end a start half way: a machine killed while it is made
        // is left in a state only `colima stop --force` clears.
        return await Task.detached {
            do {
                let result = try await LiveOutput.watching({ onOutput?($0) }) {
                    try await ProcessRunner.run(colima, arguments + ["--profile", profile], environment: environment, timeout: timeout)
                }
                return (result.status, result.output, result.timedOut)
            } catch {
                return (-1, error.localizedDescription, false)
            }
        }.value
    }
}

/// Whether a Docker engine answers on a unix socket: `GET /_ping` is `200 OK`.
public enum DockerPing {
    public static func answers(at socket: String, timeout: Duration = .seconds(2)) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: check(socket, seconds: max(1, Int(timeout.components.seconds))))
            }
        }
    }

    static func check(_ path: String, seconds: Int) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        // A longer path doesn't fit; docker itself couldn't use it.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + [0]) }
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return false }
        let request = Array("GET /_ping HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n".utf8)
        guard send(fd, request, request.count, 0) == request.count else { return false }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while response.count < 16_384 {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[..<count])
            if complete(response) { break }
        }
        return ok(response)
    }

    /// Headers and as much body as `Content-Length` says have come.
    private static func complete(_ response: Data) -> Bool {
        let text = String(decoding: response, as: UTF8.self)
        guard let end = text.range(of: "\r\n\r\n") else { return false }
        let headers = text[..<end.lowerBound].lowercased()
        guard let line = headers.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
              let length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) else { return false }
        return text[end.upperBound...].utf8.count >= length
    }

    static func ok(_ response: Data) -> Bool {
        let text = String(decoding: response, as: UTF8.self)
        guard let end = text.range(of: "\r\n\r\n"), let status = text.split(separator: "\r\n").first else { return false }
        let parts = status.split(separator: " ")
        return parts.count >= 2 && parts[0].hasPrefix("HTTP/") && parts[1] == "200" && text[end.upperBound...].contains("OK")
    }
}

/// Starts the Colima profiles whose engines a run needs, once per profile however many runs ask at the same time.
///
/// `colima start --profile <profile>` only: nothing is stopped, restarted or switched. A start that has begun is
/// not killed when the runs waiting for it stop or give up at the timeout — `colima start` ended half way leaves a
/// machine only a forced stop clears — it ends by itself; the next run for the profile joins it or finds it up.
public actor ColimaEngines {
    public static let shared = ColimaEngines()

    /// How long a profile gets to start and answer; the first start downloads a machine image.
    public static let timeout = Duration.seconds(300)

    public enum Outcome: Equatable, Sendable {
        /// The engine was answering already; nothing was started.
        case alreadyUp
        /// Started, and it answers now.
        case started
        /// colima isn't here: nothing can be started.
        case notInstalled
        /// colima ended with an error; the last line of what it said.
        case failed(String)
        /// It didn't come up within the timeout.
        case timedOut
        /// The caller stopped waiting.
        case cancelled
    }

    private let locate: @Sendable () -> String?
    private let ping: @Sendable (String) async -> Bool
    private let timeout: Duration
    private let pollInterval: Duration
    private let path: String

    /// One start in progress, with the runs waiting for it.
    private final class Start {
        var waiters: [Int: CheckedContinuation<Outcome, Never>] = [:]
        var sinks: [Int: @Sendable (String) -> Void] = [:]
        /// What it has printed, for the runs that join later.
        var log = ""
        var task: Task<Void, Never>?
        /// The waiters were told it took too long; colima goes on to its own end.
        var expired = false
        /// colima is done; only the engine's answer is waited for.
        var colimaEnded = false
    }

    private var starts: [ColimaTarget: Start] = [:]
    private var nextID = 0

    public init(locate: @escaping @Sendable () -> String? = { ColimaCLI.locate() },
                ping: @escaping @Sendable (String) async -> Bool = { await DockerPing.answers(at: $0) },
                timeout: Duration = ColimaEngines.timeout, pollInterval: Duration = .seconds(1), path: String = ColimaCLI.defaultPath) {
        self.locate = locate
        self.ping = ping
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.path = path
    }

    /// The starts in progress.
    var running: Int { starts.count }

    /// Whether a run is having the profile started now: the Containers page's Start or Restart waits for it, rather
    /// than start it a second time or force it to stop half way.
    public func isStarting(profile: String) -> Bool {
        starts.keys.contains { $0.profile == profile }
    }

    /// Makes sure the profile's engine answers: it does already, or it is started and waited for. `output` gets what
    /// colima prints while it does, in order; `waiting` is called once when there is a start to wait for, before any
    /// of it (not when the engine answers already). Cancelling the caller ends the wait at once with `.cancelled`.
    public func ensure(_ target: ColimaTarget, output: @escaping @Sendable (String) -> Void = { _ in },
                       waiting: @escaping @Sendable () -> Void = {}) async -> Outcome {
        if Task.isCancelled { return .cancelled }
        if starts[target] == nil {
            if await ping(target.socketPath) { return .alreadyUp }
            if Task.isCancelled { return .cancelled }
        }
        // Another run may have begun the start while this one pinged.
        if starts[target] == nil {
            guard let colima = locate() else { return .notInstalled }
            let start = Start()
            starts[target] = start
            start.task = Task { await self.perform(target, colima: colima, start: start) }
        }
        guard let start = starts[target] else { return .cancelled }
        // The original deadline has already fired. Joining now would leave a new waiter
        // without a timer until the background process ends.
        if start.expired {
            if await ping(target.socketPath) { return .alreadyUp }
            return Task.isCancelled ? .cancelled : .timedOut
        }
        nextID += 1
        let id = nextID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                start.waiters[id] = continuation
                start.sinks[id] = output
                waiting()
                if !start.log.isEmpty { output(start.log) }
            }
        } onCancel: {
            Task { await self.leave(target, id) }
        }
    }

    private func leave(_ target: ColimaTarget, _ id: Int) {
        guard let start = starts[target] else { return }
        start.sinks[id] = nil
        start.waiters.removeValue(forKey: id)?.resume(returning: .cancelled)
    }

    private func say(_ text: String, in start: Start) {
        start.log += text
        for sink in start.sinks.values { sink(text) }
    }

    /// The runs waiting gave up at the deadline; the start goes on without accepting new waiters.
    private func expire(_ start: Start, of target: ColimaTarget) {
        start.expired = true
        // With colima over, nothing goes on: gone from the table first, as at an end.
        if start.colimaEnded, starts[target] === start { starts[target] = nil }
        let waiting = start.waiters
        start.waiters = [:]
        start.sinks = [:]
        for continuation in waiting.values { continuation.resume(returning: .timedOut) }
    }

    private func perform(_ target: ColimaTarget, colima: String, start: Start) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let (lines, sink) = AsyncStream.makeStream(of: String.self)
        let relay = Task { for await text in lines { say(text, in: start) } }
        // The runs wait until the deadline; colima itself isn't killed then — ended half way, a machine is left in
        // a state only a forced stop clears (a review, 2026-12-17) — it gets an hour, as a start by hand has.
        let expiry = Task { [timeout] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { self.expire(start, of: target) }
        }
        let result = await ColimaCLI.run(colima, ["start"], profile: target.profile, home: target.home, path: path,
                                         timeout: max(timeout, .seconds(3600))) { sink.yield($0) }
        start.colimaEnded = true
        sink.finish()
        await relay.value
        // What it printed as it ended — a start that fails at once — comes only with its output, not live.
        let rest = result.output.hasPrefix(start.log) ? String(result.output.dropFirst(start.log.count)) : start.log.isEmpty ? result.output : ""
        if !rest.isEmpty { say(rest, in: start) }
        var outcome = Outcome.started
        if result.timedOut {
            outcome = .timedOut
        } else if result.status != 0 {
            // Something else may have brought it up meanwhile.
            if !(await ping(target.socketPath)) {
                outcome = .failed(result.output.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "colima exited with status \(result.status)")
            }
        } else {
            // colima is done; the engine answers a moment later.
            while true {
                if start.expired { outcome = .timedOut; break }
                if start.waiters.isEmpty { outcome = .cancelled; break }
                if await ping(target.socketPath) { break }
                if clock.now >= deadline { outcome = .timedOut; break }
                try? await Task.sleep(for: pollInterval)
            }
        }
        expiry.cancel()
        if start.expired, outcome == .cancelled { outcome = .timedOut }
        // Gone from the table before anyone is told, so that a run asking next begins afresh — unless a newer start
        // took its place meanwhile.
        if starts[target] === start { starts[target] = nil }
        let waiting = start.waiters
        start.waiters = [:]
        start.sinks = [:]
        for continuation in waiting.values { continuation.resume(returning: outcome) }
    }
}
