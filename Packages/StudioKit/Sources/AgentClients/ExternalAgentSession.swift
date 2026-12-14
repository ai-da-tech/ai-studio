import AgentKit
import Environments
import Foundation

/// What an external agent reports while it works on a prompt.
public enum AgentUpdate: Sendable, Equatable {
    case message(String)
    case thought(String)
    /// A tool call started or changed: its id, title, kind (`read`, `edit`, `execute`…) and status.
    case tool(id: String, title: String?, kind: String?, status: String?)
    /// More on a tool call: its full input, its output so far, the files it changes.
    case toolDetail(id: String, input: String?, output: String?, changes: [FileChange])
    /// The agent's plan, as a whole: each entry with its status.
    case plan([String])
    /// The tokens the turn took, as far as the agent says.
    case usage(TokenUsage)
    /// Tokens guessed while the turn runs, a call to the model at a time (`ACPUsageEstimate`): the agent's own
    /// count at the end, where it gives one, replaces them.
    case estimated(TokenUsage)
    /// The turn ended: `end_turn`, `max_tokens`, `refusal`, `cancelled`…
    case finished(String)
}

/// A way the agent offers to log in, from its `initialize` answer.
public struct AgentAuthMethod: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?
    /// `agent`: the agent does it on `authenticate`; `terminal`: run the agent with `args` in a terminal.
    public let type: String
    public let args: [String]

    public init(id: String, name: String, description: String?, type: String, args: [String]) {
        self.id = id
        self.name = name
        self.description = description
        self.type = type
        self.args = args
    }
}

/// What the user is asked when the agent wants to do something, and the options it gives.
public struct AgentPermissionRequest: Sendable, Equatable {
    public struct Option: Sendable, Equatable {
        public let id: String
        public let name: String
        /// `allow_once`, `allow_always`, `reject_once`, `reject_always`.
        public let kind: String
    }

    public let title: String
    public let kind: String?
    public let detail: String
    public let options: [Option]
    /// The agent's own name for the tool, where it gives one: Claude Code's `_meta.claudeCode.toolName`.
    public var toolName: String?

    public init(title: String, kind: String?, detail: String, options: [Option], toolName: String? = nil) {
        self.title = title
        self.kind = kind
        self.detail = detail
        self.options = options
        self.toolName = toolName
    }

    /// A call to one of AI Studio's own tools through `AIStudio mcp tools`: the bridge puts it through the
    /// conversation's mode and permission gate itself, so the agent's asking first isn't asked of the user twice.
    public var callsAIStudio: Bool {
        toolName?.hasPrefix("mcp__\(StudioToolsServer.name)__") ?? false
    }
}

/// An external coding agent — Claude, Codex, Gemini CLI, OpenCode… — over the Agent Client Protocol (v1), on
/// the project's host. Its file reads and writes and its terminals go through the host, so it works the same on
/// this Mac, over SSH and in a sandbox; what it may do is asked through `permission`.
public actor ExternalAgentSession {
    public let name: String
    public private(set) var authMethods: [AgentAuthMethod] = []
    public private(set) var agentInfo: String?
    private let connection: ACPConnection
    private let host: any ProjectHost
    private let folder: String
    /// The session the agent works in; kept by the client to continue it after the process is closed.
    public private(set) var sessionID: String?
    /// Whether the agent can take up a session it had before: `session/resume`, or `session/load`, which replays it.
    private var resumes = false
    private var loads = false
    /// While a loaded session's history is replayed: those updates are the past, not this turn.
    private var replaying = false

    /// Whether a session closed can be continued in a new process.
    public var canContinue: Bool { resumes || loads }
    private var updates: AsyncStream<AgentUpdate>.Continuation?
    /// What the session's calls to the model take, guessed from what passes; kept between turns, as the
    /// conversation is.
    private var estimate = ACPUsageEstimate()
    /// Notifications taken off the connection's stream and handled.
    private var handled = 0
    /// Who waits for a count of handled notifications: woken when it's reached, or after two seconds.
    private var waitingFor: [UUID: (count: Int, wake: CheckedContinuation<Void, Never>)] = [:]
    private var terminals: [String: Terminal] = [:]
    /// Which tool call shows each terminal, as the agent said in the call's content.
    private var terminalTools: [String: String] = [:]
    /// What the agent lets the user choose for the session — model, mode, thinking — as it said last.
    public private(set) var configOptions: [AgentConfigOption] = []
    private var optionsChanged: (@Sendable ([AgentConfigOption]) -> Void)?
    private let permission: @Sendable (AgentPermissionRequest) async -> String?

    /// A command the agent runs in a "terminal", with what it printed so far and how it ended.
    private struct Terminal {
        let command: RunningCommand
        let limit: Int
        var output = ""
        var truncated = false
        var exit: Int32?
        var waiters: [CheckedContinuation<Int32, Never>] = []
        /// When its output last went to the transcript, and whether more came since.
        var shownAt: ContinuousClock.Instant?
        var unshown = false
    }

    /// Starts the agent with `launch` and connects; `folder` is where it works, on `host`. `permission` answers
    /// the agent's requests to act with an option id, or nil to refuse.
    public init(
        name: String, launch: ProcessLaunch, host: any ProjectHost, folder: String,
        permission: @escaping @Sendable (AgentPermissionRequest) async -> String?
    ) throws {
        self.name = name
        self.host = host
        self.folder = folder
        self.permission = permission
        connection = ACPConnection(channel: try ProcessChannel(launch))
    }

    /// `initialize`: says what this client can do and learns how the agent logs in.
    public func connect() async throws {
        await connection.setHandler { [weak self] method, params in
            guard let self else { throw ACPConnection.RemoteError(code: -32603, message: "Gone.") }
            return try await self.answer(method, params)
        }
        Task { [connection] in
            for await notification in connection.notifications {
                if notification.method == "session/update" { self.received(notification.params["update"] ?? .null) }
                self.countHandled()
            }
            self.finishUpdates("ended")
        }
        let result = try await connection.request("initialize", .object([
            "protocolVersion": .number(1),
            "clientCapabilities": .object([
                "fs": .object(["readTextFile": .bool(true), "writeTextFile": .bool(true)]),
                "terminal": .bool(true),
            ]),
            "clientInfo": .object(["name": .string("ai-studio"), "title": .string("AI Studio"), "version": .string("0.1")]),
        ]))
        let capabilities = result["agentCapabilities"]
        loads = capabilities?["loadSession"] == .bool(true)
        resumes = capabilities?["sessionCapabilities"]?["resume"] != nil
        if let info = result["agentInfo"] {
            agentInfo = [info["title"]?.stringValue ?? info["name"]?.stringValue, info["version"]?.stringValue].compactMap { $0 }.joined(separator: " ")
        }
        authMethods = (result["authMethods"]?.arrayValue ?? []).compactMap { item in
            guard let id = item["id"]?.stringValue else { return nil }
            return AgentAuthMethod(
                id: id, name: item["name"]?.stringValue ?? id, description: item["description"]?.stringValue,
                type: item["type"]?.stringValue ?? "agent", args: item["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
            )
        }
    }

    /// Logs in with one of the agent's own methods (not a terminal one).
    public func authenticate(_ methodID: String) async throws {
        _ = try await connection.request("authenticate", .object(["methodId": .string(methodID)]))
    }

    /// `session/new` in the working folder, with MCP servers for the agent (stdio ones: absolute command).
    /// `meta` goes as the request's `_meta`, for what one agent takes beyond the protocol.
    public func startSession(mcpServers: JSONValue = .array([]), meta: JSONValue? = nil) async throws {
        var params: [String: JSONValue] = ["cwd": .string(folder), "mcpServers": mcpServers]
        if let meta { params["_meta"] = meta }
        let result = try await connection.request("session/new", .object(params))
        guard let id = result["sessionId"]?.stringValue else { throw ACPConnection.RemoteError(code: -32603, message: "The agent gave no session.") }
        sessionID = id
        // Config options supersede modes; an agent that offers only modes still gets its mode chosen.
        var options = AgentConfigOption.parse(result["configOptions"])
        if options.isEmpty, let modes = AgentConfigOption.modes(result["modes"]) { options = [modes] }
        setOptions(options)
    }

    /// Takes up session `id` of an earlier process of the same agent, in the same folder: `session/resume`, or
    /// `session/load` with the history it replays left out. The conversation goes on where it was.
    public func continueSession(_ id: String, mcpServers: JSONValue = .array([]), meta: JSONValue? = nil) async throws {
        guard canContinue else { throw ACPConnection.RemoteError(code: -32601, message: "The agent can't continue a session.") }
        var params: [String: JSONValue] = ["sessionId": .string(id), "cwd": .string(folder), "mcpServers": mcpServers]
        if let meta { params["_meta"] = meta }
        let result: JSONValue
        if resumes {
            result = try await connection.request("session/resume", .object(params))
        } else {
            replaying = true
            defer { replaying = false }
            result = try await connection.request("session/load", .object(params))
        }
        sessionID = id
        var options = AgentConfigOption.parse(result["configOptions"])
        if options.isEmpty, let modes = AgentConfigOption.modes(result["modes"]) { options = [modes] }
        if !options.isEmpty { setOptions(options) }
    }

    /// Called with the session's options whenever they change: set by the client, or by the agent itself.
    public func onConfigOptions(_ handler: @escaping @Sendable ([AgentConfigOption]) -> Void) {
        optionsChanged = handler
        handler(configOptions)
    }

    /// Sets one of the session's options; the agent answers with all of them as they are now.
    public func setOption(_ id: String, to value: String) async throws {
        guard let sessionID else { throw ACPConnection.RemoteError(code: -32603, message: "No session yet.") }
        if id == AgentConfigOption.modesID {
            _ = try await connection.request("session/set_mode", .object(["sessionId": .string(sessionID), "modeId": .string(value)]))
            setCurrent(id, value)
        } else {
            let result = try await connection.request("session/set_config_option", .object([
                "sessionId": .string(sessionID), "configId": .string(id), "value": .string(value),
            ]))
            let options = AgentConfigOption.parse(result["configOptions"])
            if options.isEmpty { setCurrent(id, value) } else { setOptions(options) }
        }
    }

    private func setOptions(_ options: [AgentConfigOption]) {
        configOptions = options
        optionsChanged?(options)
    }

    private func setCurrent(_ id: String, _ value: String) {
        guard let index = configOptions.firstIndex(where: { $0.id == id }) else { return }
        configOptions[index].currentValue = value
        optionsChanged?(configOptions)
    }

    /// Sends a prompt; the updates stream ends with `.finished` when the turn ends.
    public func prompt(_ text: String) throws -> AsyncStream<AgentUpdate> {
        guard let sessionID else { throw ACPConnection.RemoteError(code: -32603, message: "No session yet.") }
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        updates?.finish()
        updates = continuation
        estimate.asked(text.count)
        Task {
            do {
                let (result, notifications) = try await connection.counted("session/prompt", .object([
                    "sessionId": .string(sessionID),
                    "prompt": .array([.object(["type": .string("text"), "text": .string(text)])]),
                ]))
                // The turn's last words came as notifications before the answer: they go out before it ends.
                await handled(notifications)
                if let written = estimate.flush() { updates?.yield(.estimated(written)) }
                if let usage = Self.usage(result["usage"]) { updates?.yield(.usage(usage)) }
                finishUpdates(result["stopReason"]?.stringValue ?? "end_turn")
            } catch {
                updates?.yield(.message("\n\(error.localizedDescription)"))
                finishUpdates("error")
            }
        }
        return stream
    }

    public func cancel() async throws {
        guard let sessionID else { return }
        try await connection.notify("session/cancel", .object(["sessionId": .string(sessionID)]))
    }

    public func close() {
        for terminal in terminals.values { terminal.command.stop() }
        terminals = [:]
        terminalTools = [:]
        connection.close()
    }

    private func countHandled() {
        handled += 1
        for (id, waiter) in waitingFor where waiter.count <= handled {
            waitingFor[id] = nil
            waiter.wake.resume()
        }
    }

    /// A turn's tokens as ACP puts them in the prompt's answer, where the agent gives them.
    static func usage(_ value: JSONValue?) -> TokenUsage? {
        guard let value, let output = value["outputTokens"]?.intValue else { return nil }
        let input = (value["inputTokens"]?.intValue ?? 0) + (value["cachedReadTokens"]?.intValue ?? 0) + (value["cachedWriteTokens"]?.intValue ?? 0)
        return TokenUsage(input: input, output: output, cached: value["cachedReadTokens"]?.intValue ?? 0,
                          cacheWrite: value["cachedWriteTokens"]?.intValue ?? 0)
    }

    /// Waits until `count` notifications have been handled, two seconds at most — woken by the one that reaches
    /// it rather than looking every few milliseconds.
    private func handled(_ count: Int) async {
        guard handled < count else { return }
        let id = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            await self?.giveUp(id)
        }
        await withCheckedContinuation { continuation in
            waitingFor[id] = (count, continuation)
        }
        timeout.cancel()
    }

    private func giveUp(_ id: UUID) {
        waitingFor.removeValue(forKey: id)?.wake.resume()
    }

    private func finishUpdates(_ reason: String) {
        updates?.yield(.finished(reason))
        updates?.finish()
        updates = nil
    }

    // MARK: What the agent says

    private func received(_ update: JSONValue) {
        // The session's settings change between turns too.
        switch update["sessionUpdate"]?.stringValue {
        case "config_option_update":
            setOptions(AgentConfigOption.parse(update["configOptions"]))
            return
        case "current_mode_update":
            if let mode = update["currentModeId"]?.stringValue { setCurrent(AgentConfigOption.modesID, mode) }
            return
        case "usage_update":
            if let used = update["used"]?.intValue { estimate.told(used: used) }
            return
        default:
            break
        }
        // A loaded session's history replayed: it was shown when it happened.
        guard let updates, !replaying else { return }
        switch update["sessionUpdate"]?.stringValue {
        case "agent_message_chunk":
            if let text = update["content"]?["text"]?.stringValue {
                spoke(text.count)
                updates.yield(.message(text))
            }
        case "agent_thought_chunk":
            if let text = update["content"]?["text"]?.stringValue {
                spoke(text.count)
                updates.yield(.thought(text))
            }
        case "tool_call", "tool_call_update":
            guard let id = update["toolCallId"]?.stringValue else { return }
            if update["sessionUpdate"]?.stringValue == "tool_call" {
                spoke(max(40, update["rawInput"].map { "\($0)".count } ?? 0))
            }
            if let status = update["status"]?.stringValue, status == "completed" || status == "failed" {
                if let written = estimate.returned(Self.resultSize(update)) { updates.yield(.estimated(written)) }
            }
            // What it is about, once the agent says: what a command is for, or the file, from its input, else its title.
            let input = update["rawInput"]
            let subject = ["description", "file_path", "path", "pattern", "url", "query", "command"].lazy
                .compactMap { input?[$0]?.stringValue }.first { !$0.isEmpty }
            let title = subject ?? update["title"]?.stringValue
            // Claude Code names its own tools — Bash, Read, Edit — better than ACP's kinds.
            let kind = (update["_meta"]?["claudeCode"]?["toolName"]?.stringValue).map(StudioToolsServer.displayName) ?? update["kind"]?.stringValue
            updates.yield(.tool(id: id, title: title, kind: kind, status: update["status"]?.stringValue))
            detail(of: id, update, subject: subject ?? "")
        case "plan":
            let entries = (update["entries"]?.arrayValue ?? []).map { entry in
                "[\(entry["status"]?.stringValue ?? "pending")] \(entry["content"]?.stringValue ?? "")"
            }
            updates.yield(.plan(entries))
        default:
            break
        }
    }

    /// The agent said `characters` more: a call to the model starts if one had ended.
    private func spoke(_ characters: Int) {
        if let read = estimate.said(characters) { updates?.yield(.estimated(read)) }
    }

    /// How much of a finished tool call goes back to the model: its text content or raw output, its diffs' new text.
    static func resultSize(_ update: JSONValue) -> Int {
        if case .string(let raw)? = update["rawOutput"] { return raw.count }
        return (update["content"]?.arrayValue ?? []).reduce(0) { size, item in
            size + (item["content"]?["text"]?.stringValue?.count ?? 0) + (item["newText"]?.stringValue?.count ?? 0)
        }
    }

    /// The call's input in full, its output and its diffs, from an update's `rawInput` and `content`.
    private func detail(of id: String, _ update: JSONValue, subject: String) {
        var input: String?
        var fields: [String: JSONValue] = [:]
        if case .object(let raw)? = update["rawInput"] {
            fields = raw
            fields["description"] = nil
            input = RunTranscript.input(of: .object(fields), subject: subject)
        }
        let description = update["rawInput"]?["description"]?.stringValue
        var output: [String] = []
        var changes: [FileChange] = []
        for item in update["content"]?.arrayValue ?? [] {
            switch item["type"]?.stringValue {
            case "diff":
                guard let path = item["path"]?.stringValue else { continue }
                changes.append(FileChange(path: path, oldText: item["oldText"]?.stringValue, newText: item["newText"]?.stringValue ?? ""))
            case "content":
                // The command's description comes as content too; it is the step's subject, not its output.
                if let text = item["content"]?["text"]?.stringValue, text != description { output.append(RunTranscript.unfenced(text)) }
            case "terminal":
                guard let terminal = item["terminalId"]?.stringValue else { continue }
                terminalTools[terminal] = id
                if let printed = terminals[terminal]?.output { output.append(printed) }
            default:
                continue
            }
        }
        // The output as it was, not as the agent dressed it for the model.
        if case .string(let raw)? = update["rawOutput"] { output = [raw] }
        guard input != nil || !output.isEmpty || !changes.isEmpty else { return }
        updates?.yield(.toolDetail(id: id, input: input, output: output.isEmpty ? nil : output.joined(separator: "\n"), changes: changes))
    }

    /// A terminal's output so far to its tool call, at most a few times a second; the rest a moment later.
    private func showTerminal(_ id: String, final: Bool = false) {
        guard let tool = terminalTools[id], var terminal = terminals[id] else { return }
        let now = ContinuousClock.now
        if !final, let shown = terminal.shownAt, now - shown < .milliseconds(250) {
            if !terminal.unshown {
                terminal.unshown = true
                terminals[id] = terminal
                Task {
                    try? await Task.sleep(for: .milliseconds(260))
                    self.showTerminal(id)
                }
            }
            return
        }
        terminal.shownAt = now
        terminal.unshown = false
        terminals[id] = terminal
        updates?.yield(.toolDetail(id: tool, input: nil, output: terminal.output, changes: []))
    }

    // MARK: What the agent asks of the client

    private func answer(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        switch method {
        case "session/request_permission":
            return try await askPermission(params)
        case "fs/read_text_file":
            let path = try absolute(params["path"]?.stringValue)
            let text = String(decoding: try await host.read(path), as: UTF8.self)
            let line = params["line"]?.intValue
            let limit = params["limit"]?.intValue
            guard line != nil || limit != nil else { return .object(["content": .string(text)]) }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let start = max((line ?? 1) - 1, 0)
            let end = limit.map { start + min(max($0, 0), max(lines.count - start, 0)) } ?? lines.count
            return .object(["content": .string(start < end ? lines[start..<end].joined(separator: "\n") : "")])
        case "fs/write_text_file":
            let path = try absolute(params["path"]?.stringValue)
            try await host.write(Data((params["content"]?.stringValue ?? "").utf8), to: path)
            return .object([:])
        case "terminal/create":
            return try createTerminal(params)
        case "terminal/output":
            let terminal = try terminal(params)
            var result: [String: JSONValue] = ["output": .string(terminal.output), "truncated": .bool(terminal.truncated)]
            if let exit = terminal.exit { result["exitStatus"] = .object(["exitCode": .number(Double(exit)), "signal": .null]) }
            return .object(result)
        case "terminal/wait_for_exit":
            let id = params["terminalId"]?.stringValue ?? ""
            let terminal = try terminal(params)
            let code: Int32
            if let exit = terminal.exit {
                code = exit
            } else {
                code = await withCheckedContinuation { terminals[id]?.waiters.append($0) }
            }
            return .object(["exitCode": .number(Double(code)), "signal": .null])
        case "terminal/kill":
            try terminal(params).command.stop()
            return .object([:])
        case "terminal/release":
            let id = params["terminalId"]?.stringValue ?? ""
            terminals.removeValue(forKey: id)?.command.stop()
            terminalTools[id] = nil
            return .object([:])
        default:
            throw ACPConnection.RemoteError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private func askPermission(_ params: JSONValue) async throws -> JSONValue {
        let call = params["toolCall"] ?? .null
        var detail: [String] = []
        if let input = call["rawInput"], input != .null, let data = try? JSONEncoder().encode(input) {
            detail.append(String(decoding: data, as: UTF8.self))
        }
        for item in call["content"]?.arrayValue ?? [] where item["type"]?.stringValue == "diff" {
            detail.append("diff \(item["path"]?.stringValue ?? "")")
        }
        let request = AgentPermissionRequest(
            title: call["title"]?.stringValue ?? "The agent wants to act",
            kind: call["kind"]?.stringValue,
            detail: detail.joined(separator: "\n"),
            options: (params["options"]?.arrayValue ?? []).compactMap { option in
                guard let id = option["optionId"]?.stringValue else { return nil }
                return .init(id: id, name: option["name"]?.stringValue ?? id, kind: option["kind"]?.stringValue ?? "allow_once")
            },
            toolName: call["_meta"]?["claudeCode"]?["toolName"]?.stringValue
        )
        guard let chosen = await permission(request) else {
            // Refusing: the agent's own reject option if it gave one, otherwise the request is cancelled.
            if let reject = request.options.first(where: { $0.kind == "reject_once" }) {
                return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(reject.id)])])
            }
            return .object(["outcome": .object(["outcome": .string("cancelled")])])
        }
        return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(chosen)])])
    }

    private func createTerminal(_ params: JSONValue) throws -> JSONValue {
        let command = params["command"]?.stringValue ?? ""
        let args = params["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var line = ([command] + args).map { word in
            word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:,@%+".contains($0) } ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
        // An agent often passes a whole command line as `command` with no args; the shell takes it as is.
        if args.isEmpty { line = command }
        var exports = ""
        for item in params["env"]?.arrayValue ?? [] {
            guard let name = item["name"]?.stringValue, let value = item["value"]?.stringValue,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            exports += "export \(name)='\(value.replacingOccurrences(of: "'", with: "'\\''"))'; "
        }
        let cwd = params["cwd"]?.stringValue ?? folder
        let running = host.start(exports + line, in: cwd)
        let id = "term-\(UUID().uuidString.prefix(8))"
        terminals[id] = Terminal(command: running, limit: min(max(params["outputByteLimit"]?.intValue ?? 1_000_000, 1_000), 50_000_000))
        Task {
            for await event in running.events {
                switch event {
                case .output(let text): self.terminalPrinted(id, text)
                case .exited(let code): self.terminalExited(id, code)
                case .failed(let message): self.terminalPrinted(id, message); self.terminalExited(id, 127)
                }
            }
        }
        return .object(["terminalId": .string(id)])
    }

    private func terminalPrinted(_ id: String, _ text: String) {
        guard var terminal = terminals[id] else { return }
        terminal.output += text
        if terminal.output.utf8.count > terminal.limit {
            terminal.output = String(terminal.output.suffix(terminal.limit / 2))
            terminal.truncated = true
        }
        terminals[id] = terminal
        showTerminal(id)
    }

    private func terminalExited(_ id: String, _ code: Int32) {
        guard var terminal = terminals[id] else { return }
        terminal.exit = code
        let waiters = terminal.waiters
        terminal.waiters = []
        terminals[id] = terminal
        showTerminal(id, final: true)
        waiters.forEach { $0.resume(returning: code) }
    }

    private func terminal(_ params: JSONValue) throws -> Terminal {
        guard let id = params["terminalId"]?.stringValue, let terminal = terminals[id] else {
            throw ACPConnection.RemoteError(code: -32002, message: "No such terminal.")
        }
        return terminal
    }

    private func absolute(_ path: String?) throws -> String {
        guard let path, !path.isEmpty else { throw ACPConnection.RemoteError(code: -32602, message: "No path.") }
        return path.hasPrefix("/") ? path : (folder as NSString).appendingPathComponent(path)
    }
}
