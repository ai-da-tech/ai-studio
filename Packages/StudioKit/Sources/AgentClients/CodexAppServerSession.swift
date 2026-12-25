import AgentKit
import Environments
import Foundation

/// A resumed thread may already have spent tokens in an earlier process.
struct ThreadUsageMeter {
    private var previous: TokenUsage?

    init(resumed: Bool = false) {
        previous = resumed ? nil : TokenUsage(input: 0, output: 0)
    }

    mutating func update(total: TokenUsage?, last: TokenUsage?) -> TokenUsage? {
        guard let total else {
            if let previous, let last { self.previous = previous + last }
            return last
        }
        defer { previous = total }
        // Without a baseline only the last request is attributable to this run.
        guard let previous else { return last }
        guard total != previous else { return nil }
        let input = total.input - previous.input
        let output = total.output - previous.output
        let cached = total.cached - previous.cached
        guard input >= 0, output >= 0, cached >= 0, cached <= input else { return last }
        return TokenUsage(input: input, output: output, cached: cached)
    }
}

/// OpenAI's Codex through its own `codex app-server` — the JSON-RPC protocol Codex's IDE extensions speak, one
/// message per line on its standard input and output — on the project's host. This is what the codex-acp adapter
/// does in TypeScript, done here without Node: a thread per session, a turn per prompt, the turn's items as updates,
/// and what Codex wants to run or change asked through `permission`.
public actor CodexAppServerSession: CodingAgentSession {
    public let name = "Codex"
    private let connection: ACPConnection
    private let folder: String
    private let permission: @Sendable (AgentPermissionRequest) async -> String?
    private var threadID: String?
    private var turnID: String?
    /// Stop came before the turn's id did: the turn is interrupted as soon as it has one.
    private var stopRequested = false
    private var updates: AsyncStream<AgentUpdate>.Continuation?
    /// Each file change's paths and diffs, from its item, for the question when Codex asks to make it.
    private var changes: [String: [(path: String, diff: String)]] = [:]
    /// Text of the current turn's messages, kept to tell whether it ended without a word.
    private var said = false
    /// What each running command printed so far, and when it last went out.
    private var outputs: [String: (text: String, shownAt: ContinuousClock.Instant?)] = [:]
    public private(set) var version: String?
    /// A thread answering as a model (`startModelThread`): what goes wrong isn't part of its answer but
    /// `lastError`.
    private var modelThread = false
    /// What went wrong in the last turn of a model thread.
    private(set) var lastError: String?
    /// The thread's tokens so far: each update gives what was spent since the one before.
    private var meter = ThreadUsageMeter()
    /// What the last request to the model read — the thread's conversation as it stood — from Codex's token usage.
    private var context: Int?
    public var contextTokens: Int? { context }
    /// Whether the app-server is gone, and who wants to know when it goes.
    private var gone = false
    private var onEnd: (@Sendable () -> Void)?
    /// Its subagents (`spawnAgent`), each in a thread of its own, told to `onWork`.
    private var work = CodexWorkReader()
    private var workHandler: (@Sendable (AgentWorkEvent) -> Void)?

    /// The app-server is gone: its subagents' threads with it.
    private func programEnded() {
        if let workHandler { for found in work.programEnded() { workHandler(found) } }
    }

    public func onWork(_ handler: @escaping @Sendable (AgentWorkEvent) -> Void) {
        workHandler = handler
    }

    /// `turn/steer`: the message joins the turn at work, which Codex reads at its next step.
    public func steer(_ text: String) async throws -> Bool {
        guard let threadID, let turnID, updates != nil else { return false }
        _ = try await connection.request("turn/steer", .object([
            "threadId": .string(threadID), "expectedTurnId": .string(turnID),
            "input": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ]))
        return true
    }

    /// Starts `launch` (a `codex app-server`) in `folder`. `permission` answers each request to act with an option
    /// id — `accept`, `acceptForSession` — or nil to decline it.
    public init(launch: ProcessLaunch, folder: String, permission: @escaping @Sendable (AgentPermissionRequest) async -> String?) throws {
        self.folder = folder
        self.permission = permission
        connection = ACPConnection(channel: try ProcessChannel(launch))
    }

    /// `initialize` and `initialized`, as every client of the app-server begins.
    public func connect() async throws {
        await connection.setHandler { [weak self] method, params in
            guard let self else { throw ACPConnection.RemoteError(code: -32603, message: "Gone.") }
            return try await self.answer(method, params)
        }
        Task { [connection] in
            for await notification in connection.notifications {
                self.received(notification.method, notification.params)
            }
            self.programEnded()
            self.finishUpdates("ended")
            self.serverEnded()
        }
        let result = try await connection.request("initialize", .object([
            "clientInfo": .object(["name": .string("ai_studio"), "title": .string("AI Studio"), "version": .string("0.1")]),
        ]))
        version = result["userAgent"]?.stringValue
        try await connection.notify("initialized")
    }

    /// Whether Codex is logged in on its host (ChatGPT or an API key), or needs no OpenAI login at all.
    public func isLoggedIn() async throws -> Bool {
        let result: JSONValue
        do {
            result = try await connection.request("account/read", .object([:]))
        } catch let error as ACPConnection.RemoteError where Self.routingFailed(error) {
            // Retry only discovery. Replaying turn/start could run user commands twice.
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
            do {
                result = try await connection.request("account/read", .object([:]))
            } catch let repeated as ACPConnection.RemoteError where Self.routingFailed(repeated) {
                throw ACPConnection.RemoteError(code: repeated.code, message: repeated.message + "\n" +
                    String(localized: "Codex could not verify the workspace twice. Check network access and the signed-in workspace on the project host. The request was not sent."))
            }
        }
        if let account = result["account"], account != .null { return true }
        return result["requiresOpenaiAuth"] == .bool(false)
    }

    /// A request for the extensions of this file.
    func request(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        try await connection.request(method, params)
    }

    public static func routingFailed(_ error: any Error) -> Bool {
        error.localizedDescription.localizedCaseInsensitiveContains("workspace routing discovery failed")
    }

    /// Logs Codex in with an OpenAI API key; Codex keeps it in its own home on the host.
    public func logIn(apiKey: String) async throws {
        _ = try await connection.request("account/login/start", .object(["type": .string("apiKey"), "apiKey": .string(apiKey)]))
    }

    /// A thread in the folder. Codex asks before anything that isn't known to only read (`untrusted`) and writes only
    /// in the folder (`workspace-write`); `freely` runs without asking or a sandbox, as only a sandbox around it allows.
    public func startSession(freely: Bool = false) async throws {
        let result = try await connection.request("thread/start", .object(threadSettings(freely: freely).merging(["serviceName": .string("ai_studio")]) { old, _ in old }))
        guard let id = result["thread"]?["id"]?.stringValue else { throw ACPConnection.RemoteError(code: -32603, message: "Codex started no thread.") }
        meter = ThreadUsageMeter()
        context = nil
        threadID = id
    }

    /// Goes on with a thread Codex kept on the host, with the same settings as a new one: the agent still has what
    /// it read and found, and @review remembers what it asked for last time (each pass opened a new thread, 13 on
    /// one task — the user, 2026-12-15). Throws when Codex no longer has it.
    public func resumeSession(_ id: String, freely: Bool = false) async throws {
        let result = try await connection.request("thread/resume", .object(threadSettings(freely: freely).merging(["threadId": .string(id)]) { old, _ in old }))
        guard let resumed = result["thread"]?["id"]?.stringValue else { throw ACPConnection.RemoteError(code: -32603, message: "Codex resumed no thread.") }
        meter = ThreadUsageMeter(resumed: true)
        context = nil
        threadID = resumed
    }

    /// The thread this session works in, to go on with later.
    public var thread: String? { threadID }

    private func threadSettings(freely: Bool) -> [String: JSONValue] {
        [
            "cwd": .string(folder),
            "approvalPolicy": .string(freely ? "never" : "untrusted"),
            "sandbox": .string(freely ? "danger-full-access" : "workspace-write"),
        ]
    }

    /// A thread for answering in words only, as a model by subscription: nothing it runs may write (`read-only`)
    /// and nothing is asked (`never`), the instructions its developer's, the thread not kept on the host.
    func startModelThread(model: String?, instructions: String, context: Int?) async throws {
        var params: [String: JSONValue] = [
            "approvalPolicy": .string("never"),
            "sandbox": .string("read-only"),
            "ephemeral": .bool(true),
            "serviceName": .string("ai_studio"),
        ]
        if let model { params["model"] = .string(model) }
        if !instructions.isEmpty { params["developerInstructions"] = .string(instructions) }
        if let context { params["config"] = .object(["model_context_window": .number(Double(context))]) }
        let result = try await connection.request("thread/start", .object(params))
        guard let id = result["thread"]?["id"]?.stringValue else { throw ACPConnection.RemoteError(code: -32603, message: "Codex started no thread.") }
        threadID = id
        modelThread = true
    }

    /// Calls `action` once the app-server has gone — now, if it has.
    func whenEnded(_ action: @escaping @Sendable () -> Void) {
        if gone { action() } else { onEnd = action }
    }

    private func serverEnded() {
        gone = true
        onEnd?()
        onEnd = nil
    }

    private var codingModel: String?
    private var codingEffort: String?

    public func configureCoding(model: String?, effort: String?) {
        codingModel = model
        codingEffort = effort
    }

    public func prompt(_ text: String) throws -> AsyncStream<AgentUpdate> {
        try prompt(text, effort: codingEffort)
    }

    /// A turn, at `effort` where given (it stays for the turns after).
    func prompt(_ text: String, effort: String?) throws -> AsyncStream<AgentUpdate> {
        guard let threadID else { throw ACPConnection.RemoteError(code: -32603, message: "No thread yet.") }
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        updates?.finish()
        updates = continuation
        turnID = nil
        stopRequested = false
        said = false
        lastError = nil
        Task {
            do {
                var params: [String: JSONValue] = [
                    "threadId": .string(threadID),
                    "input": .array([.object(["type": .string("text"), "text": .string(text)])]),
                ]
                if let codingModel { params["model"] = .string(codingModel) }
                if let effort { params["effort"] = .string(effort) }
                let result = try await connection.request("turn/start", .object(params))
                started(result["turn"]?["id"]?.stringValue)
            } catch {
                failed(error.localizedDescription)
                finishUpdates("error")
            }
        }
        return stream
    }

    public func cancel() async throws {
        guard let threadID else { return }
        guard let turnID else {
            if updates != nil { stopRequested = true }
            return
        }
        _ = try await connection.request("turn/interrupt", .object(["threadId": .string(threadID), "turnId": .string(turnID)]))
    }

    public func close() {
        connection.close()
    }

    private func started(_ id: String?) {
        guard turnID == nil, let id else { return }
        turnID = id
        if stopRequested, let threadID {
            stopRequested = false
            Task { [connection] in
                _ = try? await connection.request("turn/interrupt", .object(["threadId": .string(threadID), "turnId": .string(id)]))
            }
        }
    }

    /// What went wrong: told in the turn's words to an agent's user, kept aside in a model's thread.
    private func failed(_ message: String) {
        // The `error` notification and the failed turn both carry it: told once.
        guard message != lastError else { return }
        lastError = message
        if !modelThread { updates?.yield(.message("\n\(message)")) }
    }

    private func finishUpdates(_ reason: String) {
        updates?.yield(.finished(reason))
        updates?.finish()
        updates = nil
    }

    // MARK: What Codex says

    private func received(_ method: String, _ params: JSONValue) {
        if let thread = params["threadId"]?.stringValue, thread != threadID {
            // A subagent's thread: its items are its steps and its answer, not this turn's.
            if method == "item/started" || method == "item/completed", let workHandler {
                for found in work.events(inThread: thread, item: params["item"] ?? .null, completed: method == "item/completed") { workHandler(found) }
            }
            return
        }
        if method == "item/started" || method == "item/completed", let workHandler {
            for found in work.events(fromItem: params["item"] ?? .null) { workHandler(found) }
        }
        switch method {
        case "turn/started":
            started(params["turn"]?["id"]?.stringValue)
        case "item/agentMessage/delta":
            if let delta = params["delta"]?.stringValue, !delta.isEmpty {
                said = true
                updates?.yield(.message(delta))
            }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            if let delta = params["delta"]?.stringValue { updates?.yield(.thought(delta)) }
        case "item/started", "item/completed":
            item(params["item"] ?? .null)
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"]?.stringValue, let delta = params["delta"]?.stringValue else { return }
            var output = outputs[id] ?? ("", nil)
            output.text += delta
            if output.text.count > RunTranscript.outputLimit * 2 { output.text = String(output.text.suffix(RunTranscript.outputLimit)) }
            // A few times a second is enough to watch it; the whole comes with the item's end.
            let now = ContinuousClock.now
            if output.shownAt.map({ now - $0 >= .milliseconds(250) }) ?? true {
                output.shownAt = now
                updates?.yield(.toolDetail(id: id, input: nil, output: output.text, changes: []))
            }
            outputs[id] = output
        case "thread/tokenUsage/updated":
            // What was spent since the last update, which those who listen add up: the thread's total less what it
            // was — `last`, the last request to the model, where Codex gives no total.
            func usage(_ count: JSONValue?) -> TokenUsage? {
                guard let count, let output = count["outputTokens"]?.intValue else { return nil }
                return TokenUsage(input: count["inputTokens"]?.intValue ?? 0, output: output, cached: count["cachedInputTokens"]?.intValue ?? 0)
            }
            if let last = usage(params["tokenUsage"]?["last"]), last.input > 0 { context = last.input }
            if let delta = meter.update(total: usage(params["tokenUsage"]?["total"]), last: usage(params["tokenUsage"]?["last"])) {
                updates?.yield(.usage(delta))
            }
        case "turn/plan/updated":
            let steps = (params["plan"]?.arrayValue ?? []).map { step in
                let status = switch step["status"]?.stringValue {
                case "inProgress": "in_progress"
                case let other?: other
                case nil: "pending"
                }
                return "[\(status)] \(step["step"]?.stringValue ?? "")"
            }
            updates?.yield(.plan(steps))
        case "error":
            if params["willRetry"] != .bool(true), let message = params["error"]?["message"]?.stringValue {
                failed(message)
            }
        case "turn/completed":
            let turn = params["turn"] ?? .null
            if let id = turn["id"]?.stringValue, let turnID, id != turnID { return }
            switch turn["status"]?.stringValue {
            case "interrupted":
                finishUpdates("cancelled")
            case "failed":
                if let message = turn["error"]?["message"]?.stringValue { failed(message) }
                finishUpdates("error")
            default:
                // A model's turn that said nothing but an error failed, whatever its status.
                finishUpdates(modelThread && !said && lastError != nil ? "error" : "end_turn")
            }
            turnID = nil
        default:
            break
        }
    }

    /// A tool-like item — a command, a file change, an MCP tool, a web search — as a tool call with its status.
    private func item(_ item: JSONValue) {
        guard let id = item["id"]?.stringValue, let kind = Self.toolKind(item["type"]?.stringValue) else { return }
        if item["type"]?.stringValue == "fileChange" {
            changes[id] = (item["changes"]?.arrayValue ?? []).map { ($0["path"]?.stringValue ?? "", $0["diff"]?.stringValue ?? "") }
        }
        updates?.yield(.tool(id: id, title: Self.title(of: item), kind: kind, status: Self.status(item["status"]?.stringValue)))
        let detail = Self.detail(of: item)
        if detail.input != nil || detail.output != nil || !detail.changes.isEmpty {
            updates?.yield(.toolDetail(id: id, input: detail.input, output: detail.output, changes: detail.changes))
        }
        if item["status"]?.stringValue != "inProgress" { outputs[id] = nil }
    }

    /// An item's command and output, its files' changes, a tool's arguments.
    static func detail(of item: JSONValue) -> (input: String?, output: String?, changes: [FileChange]) {
        switch item["type"]?.stringValue {
        case "commandExecution":
            let output = item["aggregatedOutput"]?.stringValue
            return (item["command"]?.stringValue, output?.isEmpty == false ? output : nil, [])
        case "fileChange":
            let changes = (item["changes"]?.arrayValue ?? []).compactMap { change -> FileChange? in
                guard let path = change["path"]?.stringValue, let diff = change["diff"]?.stringValue else { return nil }
                switch change["kind"]?["type"]?.stringValue ?? change["kind"]?.stringValue {
                case "add": return FileChange(path: path, oldText: nil, newText: diff)
                case "delete": return FileChange(path: path, oldText: diff, newText: "")
                default: return FileChange(path: path, patch: diff)
                }
            }
            return (nil, nil, changes)
        case "mcpToolCall", "dynamicToolCall":
            return (item["arguments"].flatMap { RunTranscript.input(of: $0, subject: "") }, nil, [])
        default:
            return (nil, nil, [])
        }
    }

    static func toolKind(_ type: String?) -> String? {
        switch type {
        case "commandExecution": "execute"
        case "fileChange": "edit"
        case "mcpToolCall", "dynamicToolCall": "other"
        case "webSearch": "fetch"
        default: nil
        }
    }

    static func title(of item: JSONValue) -> String? {
        switch item["type"]?.stringValue {
        case "commandExecution": item["command"]?.stringValue
        case "fileChange": (item["changes"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }.joined(separator: ", ")
        case "mcpToolCall": [item["server"]?.stringValue, item["tool"]?.stringValue].compactMap { $0 }.joined(separator: ".")
        case "dynamicToolCall": item["tool"]?.stringValue
        case "webSearch": item["query"]?.stringValue
        default: nil
        }
    }

    /// The ACP names the app shows: `in_progress`, `completed`, `failed` (a declined one too). Items without a
    /// status, such as a web search, are done when they complete.
    static func status(_ status: String?) -> String {
        switch status {
        case "inProgress": "in_progress"
        case "failed", "declined": "failed"
        default: "completed"
        }
    }

    // MARK: What Codex asks

    private func answer(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        switch method {
        case "item/commandExecution/requestApproval":
            let command = params["command"]?.stringValue ?? "a command"
            let detail = [params["reason"]?.stringValue, params["cwd"]?.stringValue.map { "in \($0)" }].compactMap { $0 }.joined(separator: "\n")
            let request = AgentPermissionRequest(title: command, kind: "execute", detail: detail.isEmpty ? command : "\(command)\n\(detail)", options: Self.options)
            return .object(["decision": .string(await permission(request) ?? "decline")])
        case "item/fileChange/requestApproval":
            // The item's `item/started`, with the diff, comes before its request but is handled on its own: a moment
            // is given for it, so the request shows what it changes.
            let item = params["itemId"]?.stringValue ?? ""
            for _ in 0..<50 where changes[item] == nil {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let found = changes[item] ?? []
            let paths = found.map(\.path).joined(separator: ", ")
            let diff = found.map { "\($0.path)\n\($0.diff)" }.joined(separator: "\n")
            let reason = params["reason"]?.stringValue
            let request = AgentPermissionRequest(
                title: paths.isEmpty ? "Change files" : "Change \(paths)", kind: "edit",
                detail: [reason, diff.isEmpty ? nil : diff].compactMap { $0 }.joined(separator: "\n"), options: Self.options
            )
            return .object(["decision": .string(await permission(request) ?? "decline")])
        case "item/permissions/requestApproval":
            // More room than the sandbox gives (network, other folders): not granted from here.
            return .object(["permissions": .object([:])])
        case "item/tool/requestUserInput":
            return .object(["answers": .object([:])])
        case "mcpServer/elicitation/request":
            return .object(["action": .string("decline")])
        default:
            throw ACPConnection.RemoteError(code: -32601, message: "Method not found: \(method)")
        }
    }

    static let options = [
        AgentPermissionRequest.Option(id: "accept", name: "Allow", kind: "allow_once"),
        AgentPermissionRequest.Option(id: "acceptForSession", name: "Allow for This Session", kind: "allow_always"),
        AgentPermissionRequest.Option(id: "decline", name: "Don’t Allow", kind: "reject_once"),
    ]
}
