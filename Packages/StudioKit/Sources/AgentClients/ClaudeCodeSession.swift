import AgentKit
import Environments
import Foundation

/// A coding agent AI Studio talks to while it works on prompts: an ACP agent, or a command-line agent driven
/// through its own programmatic mode.
public protocol CodingAgentSession: Actor {
    func prompt(_ text: String) throws -> AsyncStream<AgentUpdate>
    func cancel() async throws
    func close()
    /// Called with a turn the agent takes by itself, between the user's — its background work (a command, a
    /// subagent, a workflow) finished and it goes on with the result. Its stream ends with `.finished`.
    func onUnprompted(_ handler: @escaping @Sendable (AsyncStream<AgentUpdate>) -> Void)
    /// Called with what the agent's subagents, workflows and background commands do, as it comes — between turns too.
    func onWork(_ handler: @escaping @Sendable (AgentWorkEvent) -> Void)
    /// Gives the turn at work more from the user: the agent reads it at its next step and takes it into account
    /// in the same turn. False when the agent can't take a message in the middle of a turn, or no turn is at work.
    func steer(_ text: String) async throws -> Bool
    /// The size, in tokens, of the conversation as the agent's next call to the model reads it, as far as the agent
    /// says or it can be guessed; nil when unknown. A new session is started when it passes the setting's limit.
    var contextTokens: Int? { get }
}

extension CodingAgentSession {
    /// An agent that tells no size of its conversation.
    public var contextTokens: Int? { nil }
    /// An agent that never works between turns.
    public func onUnprompted(_ handler: @escaping @Sendable (AsyncStream<AgentUpdate>) -> Void) {}
    /// An agent that tells nothing of work beside its own.
    public func onWork(_ handler: @escaping @Sendable (AgentWorkEvent) -> Void) {}
    /// An agent that takes nothing in the middle of a turn.
    public func steer(_ text: String) async throws -> Bool { false }
}

extension ExternalAgentSession: CodingAgentSession {}

/// Claude Code's own command line, as it comes in a Docker Sandbox's `claude` kit: `claude -p` with stream-json
/// in and out. One process serves the whole conversation, so Claude remembers the earlier turns.
public actor ClaudeCodeSession: CodingAgentSession {
    private let channel: any ByteChannel
    private var buffer = Data()
    private var updates: AsyncStream<AgentUpdate>.Continuation?
    private var answered = false
    /// Who takes a turn Claude starts by itself, its background work done (`onUnprompted`).
    private var unpromptedHandler: (@Sendable (AsyncStream<AgentUpdate>) -> Void)?
    /// Tool calls that run on in the background, by id: told as such when their result comes.
    private var backgroundCalls: Set<String> = []
    private var work = ClaudeWorkReader()
    private var workHandler: (@Sendable (AgentWorkEvent) -> Void)?
    public private(set) var sessionID: String?
    /// Stop was asked of the turn at work and its `result` has not come yet.
    private var interrupted = false
    /// A new turn was sent over an interrupted one: what is left of the old turn, up to its `result`, is not the new one's.
    private var discarding = false
    /// Claude Code found no conversation with the session it was told to resume (it says so on its standard error).
    public private(set) var resumeFailed = false
    private var diagnosticsTask: Task<Void, Never>?

    public func onWork(_ handler: @escaping @Sendable (AgentWorkEvent) -> Void) {
        workHandler = handler
    }

    /// Claude Code reads a message sent while it works at its next step, within the same turn (tried on 2.1.341:
    /// one `result`, the message answered in it).
    public func steer(_ text: String) async throws -> Bool {
        guard updates != nil else { return false }
        try send(Self.userMessage(text))
        return true
    }

    static func userMessage(_ text: String) -> JSONValue {
        .object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": .array([.object(["type": .string("text"), "text": .string(text)])])]),
        ])
    }

    public func onUnprompted(_ handler: @escaping @Sendable (AsyncStream<AgentUpdate>) -> Void) {
        unpromptedHandler = handler
    }

    /// Claude speaking with no prompt open: a turn of its own, given to `onUnprompted`; ended by its `result`.
    private func openUnprompted() {
        guard updates == nil, let unpromptedHandler else { return }
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        updates = continuation
        answered = false
        unpromptedHandler(stream)
    }
    public private(set) var model: String?

    /// What Claude Code runs with, as `env` assignments (the user, 2026-12-14: tokens spent): MCP tools' descriptions
    /// looked up when needed (`ENABLE_TOOL_SEARCH`) rather than sent with every step — AI Studio's bridge carries the
    /// project's MCP servers, dozens of tools — and the subagents' model, cheaper than the agent's, when one is set, for
    /// every subagent.
    /// `compactWindow`: the tokens at which Claude Code sums the conversation up (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`,
    /// 100K at least); every step reads the whole conversation again, so a long task's steps cost less under it.
    public static func environment(token: String?, subagentModel: String?, compactWindow: Int? = nil) -> [(key: String, value: String)] {
        var values: [(key: String, value: String)] = [("ENABLE_TOOL_SEARCH", "true")]
        if let token { values.append(("CLAUDE_CODE_OAUTH_TOKEN", token)) }
        if let subagentModel, !subagentModel.isEmpty, subagentModel.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) {
            values.append(("CLAUDE_CODE_SUBAGENT_MODEL", subagentModel))
            // Alone it leaves Explore and Plan — the reading subagents it is for — on the agent's own model, and gives
            // way to a model Claude names when it starts one: the user's choice is forced (seen 2026-12-14: Explore on Opus).
            values.append(("CLAUDE_CODE_SUBAGENT_MODEL_FORCE", "1"))
        }
        if let compactWindow, compactWindow >= minimumCompactWindow { values.append(("CLAUDE_CODE_AUTO_COMPACT_WINDOW", String(compactWindow))) }
        return values
    }

    /// The command line. `bypassPermissions` lets Claude act without asking, which only a sandbox allows; `model`
    /// and `effort` are values of `options`' choices (`default` or nil leaves Claude's own); `resume` continues an
    /// earlier session, so a session started again with another model remembers what was said. `ultracode` turns on
    /// Claude Code's Ultracode: Claude plans a workflow of many subagents for every substantive task, at the session's
    /// effort, and spends more tokens; its Workflow tool is allowed, as `-p` asks no one (Claude Code's docs, workflows).
    public static func command(skipPermissions: Bool, model: String? = nil, effort: String? = nil, resume: String? = nil,
                               ultracode: Bool = false, tools: StudioToolsServer? = nil) -> String {
        var command = "claude -p --input-format stream-json --output-format stream-json --verbose"
        // Claude 5 sends its thinking empty unless a summary is asked for.
        // Its plain file reads through Bash are turned down for Read (`ClaudeReadGuard`).
        let settings = (ultracode
            ? #"{"showThinkingSummaries":true,"ultracode":true,"permissions":{"allow":["Workflow"]}"#
            : #"{"showThinkingSummaries":true"#) + #","hooks":"# + ClaudeReadGuard.hooksJSON + "}"
        command += " --settings " + CodexSession.quote(settings)
        command += " --setting-sources ''"
        command += tools?.claudeOptions ?? " --strict-mcp-config"
        if skipPermissions { command += " --permission-mode bypassPermissions" }
        if let model = known(model, in: models) { command += " --model " + model }
        if let effort = known(effort, in: efforts) { command += " --effort " + effort }
        if let resume, !resume.isEmpty, resume.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
            command += " --resume " + resume
        }
        return command
    }

    /// Claude Code's model aliases, each the newest of its family, then the models by version.
    static let models: [AgentConfigOption.Choice] = [.init(value: defaultChoice, name: String(localized: "Default"))]
        + SubscriptionBackend.claudeModels.map { .init(value: $0.id, name: $0.name ?? $0.id) }
    /// Its effort levels; which a model takes is the model's business, a higher one runs at the highest it has.
    static let efforts: [AgentConfigOption.Choice] = [
        .init(value: defaultChoice, name: String(localized: "Default")),
        .init(value: "low", name: String(localized: "Low")),
        .init(value: "medium", name: String(localized: "Medium")),
        .init(value: "high", name: String(localized: "High")),
        .init(value: "xhigh", name: String(localized: "Extra High")),
        .init(value: "max", name: String(localized: "Max")),
    ]
    public static let defaultChoice = "default"
    /// The least window Claude Code takes for compacting.
    public static let minimumCompactWindow = 100_000
    public static let modelOption = "model"
    public static let effortOption = "effort"

    /// What the user may choose for `claude -p`, as an ACP agent would list it: set when the session starts.
    public static func options(model: String?, effort: String?) -> [AgentConfigOption] {
        [
            AgentConfigOption(id: modelOption, name: "Model", category: "model",
                              currentValue: known(model, in: models) ?? defaultChoice, choices: models),
            AgentConfigOption(id: effortOption, name: "Effort", category: "thought_level",
                              currentValue: known(effort, in: efforts) ?? defaultChoice, choices: efforts),
        ]
    }

    private static func known(_ value: String?, in choices: [AgentConfigOption.Choice]) -> String? {
        guard let value, value != defaultChoice, choices.contains(where: { $0.value == value }) else { return nil }
        return value
    }

    public init(launch: ProcessLaunch) throws {
        channel = try ProcessChannel(launch)
        Task { await self.read() }
    }

    /// Claude Code says on its standard error that a session to resume is gone, and exits.
    private func readDiagnostics() async {
        for await text in channel.diagnostics where text.localizedCaseInsensitiveContains("no conversation found") {
            resumeFailed = true
            sessionID = nil
            failureText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    private var failureText: String?

    public func prompt(_ text: String) throws -> AsyncStream<AgentUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        // A turn of Claude's own still open gives way to the user's: it ends as finished, as ACP's does, so it is
        // kept with the others.
        if let open = updates {
            open.yield(.finished("end_turn"))
            open.finish()
            // An interrupted turn ends with a `result` of its own, after which the new one begins.
            if interrupted { discarding = true }
        }
        interrupted = false
        updates = continuation
        answered = false
        try send(Self.userMessage(text))
        return stream
    }

    /// Asks Claude to stop the turn; it ends with a `result`.
    public func cancel() throws {
        if updates != nil { interrupted = true }
        try send(.object([
            "type": .string("control_request"), "request_id": .string(UUID().uuidString),
            "request": .object(["subtype": .string("interrupt")]),
        ]))
    }

    public func close() {
        channel.close()
        finish("cancelled")
    }

    private func send(_ message: JSONValue) throws {
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        try channel.send(data)
    }

    private func read() async {
        diagnosticsTask = Task { await self.readDiagnostics() }
        for await chunk in channel.incoming {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard line.first == UInt8(ascii: "{"), let event = try? JSONValue(json: Data(line)) else { continue }
                handle(event)
            }
        }
        // The process is gone, and what it ran in the background with it.
        if let workHandler { for found in work.programEnded() { workHandler(found) } }
        await diagnosticsTask?.value
        if resumeFailed, let failureText { updates?.yield(.message(failureText)) }
        finish("ended")
    }

    func handle(_ event: JSONValue) {
        if let workHandler { for found in work.events(from: event) { workHandler(found) } }
        if discarding {
            let type = event["type"]?.stringValue
            if type == "result" { discarding = false }
            if type == "result" || type == "assistant" || type == "user" { return }
        }
        switch event["type"]?.stringValue {
        case "system":
            if event["subtype"]?.stringValue == "init" {
                sessionID = event["session_id"]?.stringValue
                model = event["model"]?.stringValue
            }
        case "assistant":
            // A subagent's messages (Claude's Agent tool) name the call that started it: its words are the work
            // under that call, not the answer, and its tools show under it.
            let fromSubagent = event["parent_tool_use_id"]?.stringValue != nil
            if !fromSubagent { openUnprompted() }
            for block in event["message"]?["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    guard let text = block["text"]?.stringValue, !text.isEmpty else { continue }
                    if fromSubagent {
                        updates?.yield(.thought(text))
                    } else {
                        answered = true
                        updates?.yield(.message(text))
                    }
                case "thinking":
                    if let text = block["thinking"]?.stringValue { updates?.yield(.thought(text)) }
                case "tool_use":
                    guard let id = block["id"]?.stringValue else { continue }
                    let name = StudioToolsServer.displayName(block["name"]?.stringValue ?? "tool")
                    let title = Self.title(name, block["input"] ?? .null)
                    updates?.yield(.tool(id: id, title: fromSubagent ? "↳ " + title : title, kind: name, status: "in_progress"))
                    if AgentUpdate.startsBackground(tool: block["name"]?.stringValue, input: block["input"], response: nil) {
                        backgroundCalls.insert(id)
                    }
                    let call = ToolCall(id: id, name: name, arguments: block["input"] ?? .null)
                    let input = RunTranscript.input(of: call.arguments, subject: title)
                    let changes = RunTranscript.changes(of: call)
                    if input != nil || !changes.isEmpty {
                        updates?.yield(.toolDetail(id: id, input: input, output: nil, changes: changes))
                    }
                default:
                    break
                }
            }
        case "user":
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_result" {
                guard let id = block["tool_use_id"]?.stringValue else { continue }
                let output = block["content"]?.stringValue
                    ?? (block["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
                if !output.isEmpty { updates?.yield(.toolDetail(id: id, input: nil, output: output, changes: [])) }
                let failed = block["is_error"] == .bool(true)
                updates?.yield(.tool(id: id, title: nil, kind: nil, status: failed ? "failed" : "completed"))
                if backgroundCalls.remove(id) != nil, !failed { updates?.yield(.background(id: id)) }
            }
        case "result":
            if let usage = event["usage"], let output = usage["output_tokens"]?.intValue {
                let input = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].compactMap { usage[$0]?.intValue }.reduce(0, +)
                updates?.yield(.usage(TokenUsage(input: input, output: output, cached: usage["cache_read_input_tokens"]?.intValue ?? 0,
                                                 cacheWrite: usage["cache_creation_input_tokens"]?.intValue ?? 0)))
            }
            // An error before any answer, such as not being logged in, is the turn's answer.
            if !answered, event["is_error"] == .bool(true) || event["subtype"]?.stringValue != "success",
               let text = event["result"]?.stringValue ?? event["error"]?.stringValue, !text.isEmpty {
                updates?.yield(.message(text))
            }
            let reason = event["is_error"] == .bool(true) ? "error" : (event["stop_reason"]?.stringValue ?? "end_turn")
            finish(reason)
        default:
            break
        }
    }

    private func finish(_ reason: String) {
        interrupted = false
        discarding = false
        updates?.yield(.finished(reason))
        updates?.finish()
        updates = nil
    }

    /// What a tool call is about, for its row: `Bash git status`, `Edit main.go`.
    static func title(_ tool: String, _ input: JSONValue) -> String {
        for key in ["command", "file_path", "path", "pattern", "url", "description"] {
            if let value = input[key]?.stringValue, !value.isEmpty {
                let short = key.hasSuffix("path") ? (value as NSString).lastPathComponent : String(value.prefix(80))
                return "\(tool) \(short)"
            }
        }
        return tool
    }
}
