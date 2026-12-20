import Foundation

/// Where an engine is.
public enum EngineState: Sendable, Equatable {
    /// Its program isn't on this Mac yet.
    case notInstalled
    /// Installed, its machine not made yet: the first start makes it.
    case notCreated
    case stopped
    case running
    case failed(String)
}

/// The machine an engine runs in: how much of this Mac it may take.
public struct EngineResources: Codable, Sendable, Equatable {
    public var cpus: Int
    public var memoryGiB: Int
    public var diskGiB: Int

    public init(cpus: Int, memoryGiB: Int, diskGiB: Int) {
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
    }

    /// Half the cores and a quarter of the memory, 4–8 GiB; 100 GiB of disk, which grows only as it fills.
    public static var standard: EngineResources {
        let info = ProcessInfo.processInfo
        let memory = Int(info.physicalMemory / 1_073_741_824)
        return EngineResources(cpus: max(2, info.activeProcessorCount / 2), memoryGiB: min(8, max(4, memory / 4)), diskGiB: 100)
    }
}

/// A container engine as AI Studio sees it: a Docker Engine on this Mac, whatever runs it, reached through its
/// socket — so `docker`, `docker compose` and anything speaking Docker's API work with it. The engine in use is
/// given from outside; Lima's is the one there is.
public protocol ContainerEngine: Sendable {
    /// The Docker Engine's socket on this Mac while it runs.
    var socket: URL { get }
    func state() async -> EngineState
    /// Starts the engine, making its machine with `resources` the first time; `progress` hears what it does.
    func start(_ resources: EngineResources, progress: @escaping @Sendable (String) -> Void) async throws
    func stop() async throws
    /// Deletes the machine, its containers, images and volumes with it.
    func remove() async throws
}

public struct EngineError: LocalizedError {
    public let message: String
    /// The engine took the connection and never answered: it runs, but hangs — Colima's machine stuck, say.
    public let timedOut: Bool
    public init(_ message: String, timedOut: Bool = false) {
        self.message = message
        self.timedOut = timedOut
    }
    public var errorDescription: String? { message }
}

/// Runs a program and gives its status and output; each line of output goes to `line` as it comes.
public protocol CommandRunning: Sendable {
    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             line: (@Sendable (String) -> Void)?) async throws -> (status: Int32, output: String)
}

/// Programs as processes on this Mac.
public struct ProcessCommandRunner: CommandRunning {
    let directory: URL?
    let inheritEnvironment: Bool

    public init(directory: URL? = nil, inheritEnvironment: Bool = true) {
        self.directory = directory
        self.inheritEnvironment = inheritEnvironment
    }

    public func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    line: (@Sendable (String) -> Void)?) async throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = inheritEnvironment ? ProcessInfo.processInfo.environment.merging(environment) { $1 } : environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let collected = OutputCollector(line: line)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collected.add(data) }
        }
        // Cancelled before it started: nothing is launched. `interrupt()` on a process not launched yet throws an
        // Objective-C exception, which ended the app when a page went away while its `docker` was about to start.
        try Task.checkCancellation()
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            if process.isRunning { process.interrupt() }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        if let rest = try? pipe.fileHandleForReading.readToEnd() { collected.add(rest) }
        return (status, collected.finish())
    }
}

/// A process's output as it comes: kept whole, and handed on a line at a time.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var pending = Data()
    private let line: (@Sendable (String) -> Void)?

    init(line: (@Sendable (String) -> Void)?) { self.line = line }

    func add(_ chunk: Data) {
        let lines: [String] = lock.withLock {
            data.append(chunk)
            pending.append(chunk)
            var lines: [String] = []
            while let end = pending.firstIndex(of: 0x0A) {
                lines.append(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...end)
            }
            return lines
        }
        if let line { lines.forEach(line) }
    }

    func finish() -> String {
        lock.withLock {
            if !pending.isEmpty, let line { line(String(decoding: pending, as: UTF8.self)) }
            pending = Data()
            return String(decoding: data, as: UTF8.self)
        }
    }
}

extension ContainerEngine {
    /// An engine can still be transitioning when Studio quits. Recheck after a failed stop.
    @discardableResult
    public func stopForStudioQuit() async -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            switch await state() {
            case .notInstalled, .notCreated, .stopped: return true
            case .running, .failed:
                do { try await stop() } catch { continue }
                switch await state() {
                case .notCreated, .notInstalled, .stopped: return true
                case .running, .failed: continue
                }
            }
        }
        return false
    }
}
