import AgentKit
import Foundation
import MCP
import Store
import Synchronization
import System

/// One MCP server of a project, connected: a program AI Studio starts and talks to over stdio, or a remote
/// server over HTTP. Lists the server's tools and calls them.
public actor MCPConnection {
    public nonisolated let config: MCPServerConfig
    private let workingDirectory: URL?
    private let client = Client(name: "AI Studio", version: "1.0")
    private var process: Process?
    /// The end of what the server wrote to stderr, to say why it failed.
    private let errors = StderrTail()
    private var isConnected = false

    /// Where command-line tools live; apps started from the Dock don't have Homebrew's folders on their PATH.
    /// AI Studio's own folder comes first: programs it installed, such as atlassian-mcp.
    public static let toolPath = "\(URL.applicationSupportDirectory.appending(path: "AI Studio/bin").path(percentEncoded: false)):/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin:\(NSHomeDirectory())/yandex-cloud/bin:\(NSHomeDirectory())/google-cloud-sdk/bin"

    /// Signs in to remote servers that ask for OAuth; without it they get only the headers they were given.
    private let oauth: MCPOAuth?

    public init(config: MCPServerConfig, workingDirectory: URL? = nil, oauth: MCPOAuth? = nil) {
        self.config = config
        self.workingDirectory = workingDirectory
        self.oauth = oauth
    }

    /// Connects over `transport` instead of starting the server: for tests, with the SDK's in-memory transport.
    init(config: MCPServerConfig, transport: any Transport) async throws {
        self.config = config
        self.workingDirectory = nil
        self.oauth = nil
        _ = try await client.connect(transport: transport)
        isConnected = true
    }

    /// Starts or reaches the server and completes MCP's handshake. Gives up after `timeout` — the first start
    /// of an `npx` or `uvx` server downloads it — or as soon as the server's program exits.
    public func connect(timeout: Duration = .seconds(120)) async throws {
        guard !isConnected else { return }
        // A first sign-in waits for the user in the browser.
        let timeout = signsIn ? max(timeout, .seconds(330)) : timeout
        let outcome = FirstOutcome()
        do {
            let transport = try makeTransport(onExit: { status in
                outcome.fail(MCPConnectionError.failedToStart(reason: "The server exited with code \(status)."))
            })
            let client = client
            // Not a task group: the SDK's connect doesn't stop when cancelled, and a group would wait for it.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                outcome.set(continuation)
                Task {
                    do {
                        _ = try await client.connect(transport: transport)
                        outcome.succeed()
                    } catch {
                        outcome.fail(error)
                    }
                }
                Task {
                    try? await Task.sleep(for: timeout)
                    outcome.fail(MCPConnectionError.timedOut)
                }
            }
        } catch {
            // Give stderr's last lines a moment to arrive before quoting them.
            try? await Task.sleep(for: .milliseconds(200))
            let reason = describe(error)
            stop()
            throw MCPConnectionError.failedToStart(reason: reason)
        }
        isConnected = true
    }

    /// The server's tools, every page of them.
    public func tools() async throws -> [MCP.Tool] {
        var all: [MCP.Tool] = []
        var cursor: String?
        repeat {
            let page = try await client.listTools(cursor: cursor)
            all += page.tools
            cursor = page.nextCursor
        } while cursor != nil
        return all
    }

    /// Calls a tool and returns its content as text for the model.
    public func call(_ name: String, arguments: JSONValue) async throws -> ToolResult {
        let values = try MCPValues.mcp(from: arguments)
        guard case .object(var fields) = values else {
            throw MCPConnectionError.badArguments
        }
        let attachments = MCPValues.isAttachmentTool(name)
        let uri = attachments ? fields.removeValue(forKey: "attachment_uri")?.stringValue : nil
        let offset = attachments ? fields.removeValue(forKey: "attachment_offset")?.intValue ?? 0 : 0
        guard offset >= 0, offset == 0 || uri != nil else { throw MCPConnectionError.badArguments }
        let result = try await client.callTool(name: name, arguments: fields)
        if attachments, result.isError != true {
            return MCPValues.attachments(result.content, uri: uri, offset: offset)
        }
        return ToolResult(MCPValues.text(of: result.content), isError: result.isError ?? false)
    }

    /// Calls a tool and returns the files in its answer — images and embedded resources with their bytes — such as
    /// a tracker's attachments. Parts without bytes are left out.
    public func files(_ name: String, arguments: JSONValue) async throws -> [MCPFile] {
        let values = try MCPValues.mcp(from: arguments)
        guard case .object(let fields)? = Optional(values) else {
            throw MCPConnectionError.badArguments
        }
        let result = try await client.callTool(name: name, arguments: fields)
        if result.isError == true { throw MCPConnectionError.toolFailed(MCPValues.text(of: result.content)) }
        return MCPValues.files(of: result.content)
    }

    /// Stops the server's program, if AI Studio started one.
    public func stop() {
        if let process, process.isRunning {
            process.terminate()
            // Killed if SIGTERM didn't stop it within a second: atlassian-mcp, for one, goes on, and a task source read
            // every 30 s left a hundred of them running (the user, 2026-12-14).
            let pid = process.processIdentifier
            Task.detached {
                try? await Task.sleep(for: .seconds(1))
                if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            }
        }
        process = nil
        isConnected = false
        Task { [client] in await client.disconnect() }
    }

    /// An HTTP server that may send the user to the browser to sign in.
    private var signsIn: Bool {
        guard oauth != nil else { return false }
        switch config.transport {
        case .http(_, let headers), .sse(_, let headers): return !headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
        case .stdio: return false
        }
    }

    private func makeTransport(onExit: @escaping @Sendable (Int32) -> Void) throws -> any Transport {
        switch config.transport {
        case .stdio(let command, let args, let env):
            return try startProcess(command: command, args: args, env: env, onExit: onExit)
        case .http(let url, let headers), .sse(let url, let headers):
            guard let endpoint = URL(string: url) else { throw MCPConnectionError.badURL(url) }
            // OAuth only where no Authorization was given: a token in the headers is how the user chose to sign in.
            let authorizer = oauth.flatMap { oauth in
                headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame } ? nil : oauth.authorizer(for: endpoint)
            }
            return HTTPClientTransport(endpoint: endpoint, streaming: true, authorizer: authorizer) { request in
                var request = request
                for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                return request
            }
        }
    }

    private func startProcess(command: String, args: [String], env: [String: String], onExit: @escaping @Sendable (Int32) -> Void) throws -> any Transport {
        let process = Process()
        // Through env, so a bare command such as npx is found on the PATH below.
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [Self.expand(command)] + args.map(Self.expand)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Self.toolPath + (environment["PATH"].map { ":" + $0 } ?? "")
        for (name, value) in env { environment[name] = value }
        process.environment = environment
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        let toServer = Pipe()
        let fromServer = Pipe()
        let stderr = Pipe()
        process.standardInput = toServer
        process.standardOutput = fromServer
        process.standardError = stderr
        let errors = errors
        stderr.fileHandleForReading.readabilityHandler = { handle in errors.append(handle.availableData) }
        process.terminationHandler = { finished in onExit(finished.terminationStatus) }
        do {
            try process.run()
        } catch {
            throw MCPConnectionError.failedToStart(reason: error.localizedDescription)
        }
        self.process = process
        return StdioTransport(
            input: FileDescriptor(rawValue: fromServer.fileHandleForReading.fileDescriptor),
            output: FileDescriptor(rawValue: toServer.fileHandleForWriting.fileDescriptor)
        )
    }

    /// The error, and what the server said on stderr before it.
    private func describe(_ error: any Error) -> String {
        let said = errors.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = (error as? MCPConnectionError)?.errorDescription ?? error.localizedDescription
        return said.isEmpty ? reason : "\(reason)\n\(said)"
    }

    /// `~` at the start of a path or argument, as a shell would.
    static func expand(_ text: String) -> String {
        text.hasPrefix("~/") || text == "~" ? (text as NSString).expandingTildeInPath : text
    }
}

public enum MCPConnectionError: LocalizedError, Equatable {
    case timedOut
    case failedToStart(reason: String)
    case badURL(String)
    case badArguments
    case toolFailed(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut: "The server didn’t answer in time."
        case .failedToStart(let reason): reason
        case .badURL(let url): "Not a URL: \(url)"
        case .badArguments: "Tool arguments must be a JSON object."
        case .toolFailed(let text): text.isEmpty ? "The tool failed." : text
        }
    }
}

/// The last few kilobytes a server wrote to stderr; written from the pipe's thread, read from the connection.
final class StderrTail: Sendable {
    private let buffer = Mutex(Data())
    private let limit = 4000

    func append(_ data: Data) {
        buffer.withLock { buffer in
            buffer.append(data)
            if buffer.count > limit { buffer = buffer.suffix(limit) }
        }
    }

    var text: String {
        buffer.withLock { String(decoding: $0, as: UTF8.self) }
    }
}

/// The first of several racing results — the handshake, the timeout, the program's exit — resumes the waiting
/// connect; the rest are ignored.
final class FirstOutcome: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Void, any Error>?, early: Result<Void, any Error>?)>((nil, nil))

    func set(_ continuation: CheckedContinuation<Void, any Error>) {
        let early = state.withLock { state -> Result<Void, any Error>? in
            if let early = state.early { return early }
            state.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    func succeed() { finish(.success(())) }

    func fail(_ error: any Error) { finish(.failure(error)) }

    private func finish(_ result: Result<Void, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard state.early == nil else { return nil }
            state.early = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}
