import AgentKit
import Foundation
import Synchronization

/// JSON Schema for a tool's arguments: an object with the given properties.
func schema(_ properties: [(name: String, type: String, description: String)], required: [String]) -> JSONValue {
    .object([
        "type": .string("object"),
        "properties": .object(Dictionary(uniqueKeysWithValues: properties.map { property in
            (property.name, .object(["type": .string(property.type), "description": .string(property.description)]))
        })),
        "required": .array(required.map(JSONValue.string))
    ])
}

/// Errors a tool reports to the model as a failed result.
struct ToolFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension JSONValue {
    func string(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.isEmpty else { throw ToolFailure("Missing argument: \(key).") }
        return value
    }

    func optionalString(_ key: String) -> String? {
        self[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
    }

    func optionalInt(_ key: String) -> Int? {
        self[key]?.intValue
    }
}

/// Where secrets usually live: hidden files and folders in the home folder (`~/.ssh`, `~/.aws`, `~/.config`…),
/// `.env` files anywhere, the keychains. Reading them asks first, so an agent talked into it by something it
/// read can't pass a key on without the user seeing.
package func isPrivatePath(_ url: URL) -> Bool {
    let path = url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
    let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path(percentEncoded: false)
    let name = url.lastPathComponent.lowercased()
    if name == ".env" || name.hasPrefix(".env.") || name == ".netrc" || name.hasSuffix(".pem") || name.hasSuffix(".p12") || name.hasSuffix(".keychain-db") { return true }
    guard path.hasPrefix(home.hasSuffix("/") ? home : home + "/") else { return false }
    let inside = path.dropFirst(home.count).split(separator: "/")
    if inside.first?.hasPrefix(".") == true { return true }
    if inside.starts(with: ["Library", "Keychains"]) || inside.starts(with: ["Library", "Application Support", "AI Studio Signing"]) { return true }
    return false
}

/// A path as the model writes it: `~` is the home folder, and a relative path starts there too.
func resolvePath(_ path: String) -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
    return FileManager.default.homeDirectoryForCurrentUser.appending(path: expanded).standardizedFileURL
}

/// Cuts text to a size a model can take, saying so.
package func truncated(_ text: String, limit: Int = 100_000) -> String {
    guard text.utf8.count > limit else { return text }
    let prefix = String(decoding: Data(text.utf8).prefix(limit), as: UTF8.self)
    return prefix + "\n… [cut at \(limit) bytes]"
}

/// A command's output as a model gets it: at most `limit` bytes, keeping the start and the larger end —
/// where errors and summaries usually are — with a note of how much was left out between them.
package func clippedOutput(_ text: String, limit: Int = 20_000) -> String {
    let bytes = Data(text.utf8)
    guard bytes.count > limit else { return text }
    let head = limit / 4, tail = limit - head
    let start = String(decoding: bytes.prefix(head), as: UTF8.self)
    let end = String(decoding: bytes.suffix(tail), as: UTF8.self)
    return start + "\n… [\(bytes.count - limit) bytes of output left out] …\n" + end
}

package struct ProcessOutput: Sendable {
    package let status: Int32
    package let output: String
    package let timedOut: Bool
    var completeData: Data? = nil
}

/// Output kept while a program runs: up to half the limit from the start and the latest half,
/// so a long log keeps both its beginning and its end.
struct OutputBuffer {
    private var pending = Data()

    mutating func liveText(_ data: Data, final: Bool = false) -> String {
        pending.append(data)
        var end = pending.endIndex
        if !final {
            for index in pending.indices.reversed().prefix(3) {
                let byte = pending[index]
                if byte & 0xC0 == 0x80 { continue }
                let width = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC2 ? 2 : 1
                if end - index < width { end = index }
                break
            }
        }
        let text = String(decoding: pending[..<end], as: UTF8.self)
        pending = Data(pending[end...])
        return text
    }

    let limit: Int
    private var head = Data()
    private var tail = Data()
    private var dropped = 0

    init(limit: Int) { self.limit = limit }

    mutating func append(_ chunk: Data) {
        var chunk = chunk[...]
        let room = limit / 2 - head.count
        if room > 0 {
            head.append(chunk.prefix(room))
            chunk = chunk.dropFirst(room)
        }
        guard !chunk.isEmpty else { return }
        tail.append(chunk)
        let keep = limit - limit / 2
        if tail.count > keep {
            dropped += tail.count - keep
            tail = Data(tail.suffix(keep))
        }
    }

    var completeData: Data? { dropped == 0 ? head + tail : nil }

    var text: String {
        guard dropped > 0 else { return String(decoding: head + tail, as: UTF8.self) }
        return String(decoding: head, as: UTF8.self) + "\n… [\(dropped) bytes of output left out] …\n"
            + String(decoding: tail, as: UTF8.self)
    }
}

/// Runs a program and collects its standard output and error together.
package enum ProcessRunner {
    /// `Process` is not `Sendable`; this box hands it to the timeout and cancellation, which only read and signal it.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
        let stopped = Mutex(false)
        /// Set when the timeout stopped it.
        let timedOut = Mutex(false)

        /// Stops the program and everything it started: `Process` puts the child in a process group of its own,
        /// so the group gets SIGTERM, then SIGKILL two seconds later if anything is still there.
        func stop() {
            guard process.isRunning, stopped.withLock({ was in defer { was = true }; return !was }) else { return }
            let pid = process.processIdentifier
            if getpgid(pid) == pid { kill(-pid, SIGTERM) } else { process.terminate() }
            Task { [self] in
                try? await Task.sleep(for: .seconds(2))
                kill(-pid, SIGKILL)
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    /// Where Homebrew and other package managers put command-line tools; apps started from the Dock don't have it.
    /// Language tools installed per user come first: Go's, Cargo's, pip's, .NET's and Flutter's folders in the home
    /// folder (Flutter cloned to `~/flutter` or `~/development/flutter`, or chosen with fvm). Homebrew's rustup
    /// keeps `cargo` and `rustc` in its own keg, off Homebrew's `bin`, and its OpenJDK `java`.
    package static let toolPath: String = {
        let home = NSHomeDirectory()
        let personal = ["go/bin", ".go/bin", ".cargo/bin", ".local/bin", ".dotnet/tools", ".pub-cache/bin", "flutter/bin", "development/flutter/bin", "fvm/default/bin"].map { "\(home)/\($0)" }
        // Homebrew's OpenJDK stays in its keg too, and /usr/bin/java is only a stub until a JDK is registered.
        let brew = ["/opt/homebrew/bin", "/opt/homebrew/opt/rustup/bin", "/opt/homebrew/opt/openjdk/bin", "/usr/local/bin", "/usr/local/opt/rustup/bin", "/usr/local/opt/openjdk/bin"]
        return (personal + brew + ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/share/dotnet", "/usr/local/go/bin"]).joined(separator: ":")
    }()

    /// Runs `executable` to its end. At `timeout` it and what it started are stopped and `timedOut` is set;
    /// when the calling task is cancelled they are stopped too, and the call throws `CancellationError`.
    /// Output beyond `limit` bytes keeps its start and its end.
    /// Where a run's output goes as it comes, besides the result: set around a call that shows it live.
    @TaskLocal package static var liveOutput: (@Sendable (String) -> Void)?

    package static func run(
        _ executable: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(120),
        limit: Int = 100_000,
        input: Data? = nil,
        retainData: Bool = false
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let box = ProcessBox()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        let buffer = Mutex(OutputBuffer(limit: limit))
        // What it prints goes to the step as it comes, when the caller asked for it (the shell tool does).
        let live = liveOutput
        // Reading and keeping happen under the lock, so the end below can't take the text while a chunk already
        // read is still on its way into the buffer.
        pipe.fileHandleForReading.readabilityHandler = { handle in
            buffer.withLock { buffer in
                let data = handle.availableData
                buffer.append(data)
                if let live {
                    let chunk = buffer.liveText(data)
                    if !chunk.isEmpty { live(chunk) }
                }
            }
        }
        let result: ProcessOutput = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Mutex<Task<Void, Never>?>(nil)
                process.terminationHandler = { finished in
                    timer.withLock { $0?.cancel() }
                    pipe.fileHandleForReading.readabilityHandler = nil
                    // A chunk being read now finishes first; the rest comes after it, in order.
                    let (text, data) = buffer.withLock { buffer in
                        let tail = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                        buffer.append(tail)
                        if let live {
                            let chunk = buffer.liveText(tail, final: true)
                            if !chunk.isEmpty { live(chunk) }
                        }
                        return (buffer.text, retainData ? buffer.completeData : nil)
                    }
                    continuation.resume(returning: ProcessOutput(
                        status: finished.terminationStatus, output: text, timedOut: box.timedOut.withLock { $0 }, completeData: data
                    ))
                }
                do {
                    try process.run()
                    if let inputPipe, let input {
                        // A program that quits before reading it all would otherwise end this one with SIGPIPE.
                        _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                        // What the program reads, then the end of it.
                        try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                        try? inputPipe.fileHandleForWriting.close()
                    }
                } catch {
                    process.terminationHandler = nil
                    pipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                let watchdog = Task { [box] in
                    guard (try? await Task.sleep(for: timeout)) != nil, box.process.isRunning else { return }
                    box.timedOut.withLock { $0 = true }
                    box.stop()
                }
                timer.withLock { $0 = watchdog }
                // Cancelled while starting: the handler below ran before there was a process to stop.
                if Task.isCancelled { box.stop() }
            }
        } onCancel: {
            box.stop()
        }
        try Task.checkCancellation()
        return result
    }
}

/// What the programs started inside some work print, as they print it: for showing a long start — an engine, a
/// sandbox — line by line rather than as a spinner alone.
public enum LiveOutput {
    /// Runs on the caller's actor, as `work` does.
    nonisolated(nonsending) public static func watching<T>(_ sink: @escaping @Sendable (String) -> Void,
                                                            _ work: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        try await ProcessRunner.$liveOutput.withValue(sink, operation: work)
    }
}
