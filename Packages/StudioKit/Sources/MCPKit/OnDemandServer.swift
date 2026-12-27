import AgentKit
import AppKit
import Foundation
import MCP
import Store

/// What an MCP tool is called through: a server kept connected, or one started only for its calls.
public protocol MCPToolHost: Sendable {
    nonisolated var config: MCPServerConfig { get }
    func call(_ name: String, arguments: JSONValue) async throws -> ToolResult
}

extension MCPConnection: MCPToolHost {}

/// A server that runs only while its tools are called: Apple's Xcode bridge, whose service puts Xcode's hammer in the
/// menu bar for as long as it runs (the user, 2026-12-17: "called — it appears; done — it goes"). Agents have its
/// tools from the list kept from its last start; the first call starts it, and it stops `idle` after the last call
/// or when `release()` says the agents are done.
public actor OnDemandServer: MCPToolHost {
    public nonisolated let config: MCPServerConfig
    /// What happens before it starts and after it stops: Xcode's service quits with it when nobody else uses it.
    public struct Hooks: Sendable {
        public var willStart: @Sendable () async -> Void
        public var didStop: @Sendable () async -> Void
        public init(willStart: @escaping @Sendable () async -> Void = {}, didStop: @escaping @Sendable () async -> Void = {}) {
            self.willStart = willStart
            self.didStop = didStop
        }
    }

    private let make: @Sendable () async throws -> MCPConnection
    private let cache: URL?
    private let idle: Duration
    private let hooks: Hooks
    private let report: @Sendable (MCPHub.Status) -> Void
    private var connection: MCPConnection?
    private var starting: Task<MCPConnection, any Error>?
    private var inFlight = 0
    private var idleTimer: Task<Void, Never>?
    private var toolCount = 0

    /// - Parameters:
    ///   - make: Starts the server and connects to it.
    ///   - cache: Where its tools' list is kept between starts; none, and the list is asked for at every start.
    public init(config: MCPServerConfig, cache: URL?, idle: Duration = .seconds(60), hooks: Hooks = Hooks(),
                report: @escaping @Sendable (MCPHub.Status) -> Void = { _ in },
                make: @escaping @Sendable () async throws -> MCPConnection) {
        self.config = config
        self.cache = cache
        self.idle = idle
        self.hooks = hooks
        self.report = report
        self.make = make
    }

    /// Whether the server's program runs now.
    public var isRunning: Bool { connection != nil || starting != nil }

    /// Its tools: the list kept from its last start, else asked of it — started for that and stopped at once.
    public func tools() async throws -> [MCP.Tool] {
        if let kept = Self.kept(at: cache), !kept.isEmpty {
            toolCount = kept.count
            report(.idle(tools: kept.count))
            return kept
        }
        let tools = try await connected().tools()
        await release()
        return tools
    }

    public func call(_ name: String, arguments: JSONValue) async throws -> ToolResult {
        idleTimer?.cancel()
        inFlight += 1
        defer {
            inFlight -= 1
            if inFlight == 0 { stopWhenIdle() }
        }
        return try await connected().call(name, arguments: arguments)
    }

    /// Stops it now unless a call is under way: the agents are done.
    public func release() async {
        guard inFlight == 0, starting == nil, let running = connection else { return }
        connection = nil
        idleTimer?.cancel()
        idleTimer = nil
        await running.stop()
        report(.idle(tools: toolCount))
        await hooks.didStop()
    }

    /// Stops it whatever it is doing: the project's servers are going.
    public func stop() async {
        idleTimer?.cancel()
        starting?.cancel()
        starting = nil
        guard let running = connection else { return }
        connection = nil
        await running.stop()
        await hooks.didStop()
    }

    private func connected() async throws -> MCPConnection {
        if let connection { return connection }
        if let starting {
            let started = try await starting.value
            guard !starting.isCancelled, self.starting == starting || connection === started else {
                throw CancellationError()
            }
            return started
        }
        report(.connecting)
        let make = make, hooks = hooks
        let task = Task { () async throws -> MCPConnection in
            await hooks.willStart()
            try Task.checkCancellation()
            let connection = try await make()
            try Task.checkCancellation()
            try await connection.connect()
            return connection
        }
        starting = task
        let started: MCPConnection
        do {
            started = try await task.value
        } catch {
            if starting == task {
                starting = nil
                report(.failed(error.localizedDescription))
            }
            await hooks.didStop()
            throw error
        }
        // The SDK can finish connecting after stop() cancelled this start.
        guard starting == task else {
            await started.stop()
            await hooks.didStop()
            throw CancellationError()
        }
        connection = started
        let tools = try? await started.tools()
        guard starting == task else { throw CancellationError() }
        if let tools {
            toolCount = tools.count
            Self.keep(tools, at: cache)
        }
        report(.connected(tools: toolCount))
        starting = nil
        return started
    }

    private func stopWhenIdle() {
        idleTimer?.cancel()
        let idle = idle
        idleTimer = Task { [weak self] in
            try? await Task.sleep(for: idle)
            guard !Task.isCancelled else { return }
            await self?.release()
        }
    }

    /// The tools' list kept at `file`.
    static func kept(at file: URL?) -> [MCP.Tool]? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([MCP.Tool].self, from: data)
    }

    static func keep(_ tools: [MCP.Tool], at file: URL?) {
        guard let file, let data = try? JSONEncoder().encode(tools) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Where a server's tools are kept: one file per command, in AI Studio's folder.
    public static func cacheFile(for config: MCPServerConfig, in folder: URL = URL.applicationSupportDirectory.appending(path: "AI Studio/MCP Tools")) -> URL? {
        guard case .stdio(let command, let args, _) = config.transport else { return nil }
        let name = ([command] + args).joined(separator: " ").map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return folder.appending(path: String(name.prefix(80)) + ".json")
    }
}

/// Xcode's service that answers its bridge, and the hammer it shows in the menu bar while it runs.
public enum XcodeService {
    public static let bundleID = "com.apple.dt.mcp-server"

    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Hooks for the bridge: the service quits when the bridge stops, unless another program's bridge uses it — one
    /// left from an earlier start, with nobody's bridge, went on showing its hammer.
    public static func hooks() -> OnDemandServer.Hooks {
        OnDemandServer.Hooks(didStop: { await quitIfUnused() })
    }

    /// Quits the service when no bridge runs.
    public static func quitIfUnused() async {
        // The bridge's program has a moment to exit.
        try? await Task.sleep(for: .seconds(1.5))
        guard !bridgeRuns() else { return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) { app.terminate() }
    }

    /// Whether any program's Xcode bridge runs: Claude Code's in a terminal, say.
    static func bridgeRuns() -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "mcpbridge"]
        pgrep.standardOutput = FileHandle.nullDevice
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return true }
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }
}
