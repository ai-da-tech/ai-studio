import AgentKit
import Environments
import Foundation

/// OpenAI's Codex command line, as it comes in a Docker Sandbox's `codex` kit: each turn is a `codex exec --json`,
/// the later ones resuming the first one's thread, so Codex remembers the conversation.
public actor CodexSession: CodingAgentSession {
    private let host: any ProjectHost
    private let folder: String
    private let skipApprovals: Bool
    private let program: String
    /// AI Studio's tools as an MCP server, given to each turn.
    private let tools: StudioToolsServer?
    public private(set) var threadID: String?
    private var channel: (any ByteChannel)?
    private var updates: AsyncStream<AgentUpdate>.Continuation?
    private var answered = false
    private var failure: String?
    /// The prompt size of the last turn, from its usage; `codex exec` reports nothing else about the window.
    public var contextTokens: Int? { nil }
    /// Counts turns, so a finished turn's process can't touch the next one's updates.
    private var turn = 0
    /// Its subagents (`spawn_agent`), told to `onWork`; `codex exec` has no way to take a message mid-turn.
    private var work = CodexWorkReader()
    private var workHandler: (@Sendable (AgentWorkEvent) -> Void)?

    public func onWork(_ handler: @escaping @Sendable (AgentWorkEvent) -> Void) {
        workHandler = handler
    }

    /// `skipApprovals` runs commands without asking and without Codex's own sandbox, which only a Docker
    /// Sandbox around it allows; otherwise Codex only reads.
    public init(host: any ProjectHost, folder: String, skipApprovals: Bool, program: String = "codex", tools: StudioToolsServer? = nil, compactWindow: Int? = nil, model: String? = nil, effort: String? = nil) {
        self.compactWindow = compactWindow
        self.model = model
        self.effort = effort
        self.tools = tools
        self.host = host
        self.folder = folder
        self.skipApprovals = skipApprovals
        self.program = program
    }

    private let model: String?
    private let effort: String?
    private let compactWindow: Int?

    public static func compactOption(_ window: Int?) -> String {
        guard let window, window > 0 else { return "" }
        return " -c model_auto_compact_token_limit=\(window)"
    }

    static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The command line of a turn: a new thread, or the one before resumed.
    static func command(prompt: String, thread: String?, skipApprovals: Bool, program: String = "codex", tools: StudioToolsServer? = nil, compactWindow: Int? = nil, model: String? = nil, effort: String? = nil) -> String {
        let options = "--json --skip-git-repo-check --ignore-user-config --ignore-rules" + (skipApprovals ? " --dangerously-bypass-approvals-and-sandbox" : " --sandbox read-only")
            + compactOption(compactWindow) + (tools?.codexOptions ?? "")
        let modelFlag = model.map { " --model " + quote($0) } ?? ""
        let effortFlag = effort.map { " -c " + quote("model_reasoning_effort=" + $0) } ?? ""
        let flags = options + modelFlag + effortFlag
        if let thread {
            return "\(program) exec resume \(flags) \(quote(thread)) \(quote(prompt)) < /dev/null"
        }
        // Its input closed: given a prompt and an open input, codex waits to read more from it.
        return "\(program) exec \(flags) \(quote(prompt)) < /dev/null"
    }

    public func prompt(_ text: String) throws -> AsyncStream<AgentUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        updates?.finish()
        updates = continuation
        answered = false
        failure = nil
        let command = Self.command(prompt: text, thread: threadID, skipApprovals: skipApprovals, program: program, tools: tools, compactWindow: compactWindow, model: model, effort: effort)
        // Codex where it is — on the PATH, in ~/.local/bin, in an editor's extension — not only on the PATH.
        let channel = try ProcessChannel(host.launch(program == "codex" ? CLIAgent.codex.found(running: command) : command, in: folder))
        self.channel = channel
        turn += 1
        let current = turn
        Task { await self.read(channel, turn: current) }
        return stream
    }

    public func cancel() {
        channel?.close()
    }

    public func close() {
        channel?.close()
        channel = nil
        finish("cancelled")
    }

    private func read(_ channel: any ByteChannel, turn current: Int) async {
        var buffer = Data()
        for await chunk in channel.incoming {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard current == turn, line.first == UInt8(ascii: "{"), let event = try? JSONValue(json: Data(line)) else { continue }
                handle(event)
            }
        }
        // The process ended without saying the turn did.
        if current == turn, updates != nil {
            if !answered, let failure { updates?.yield(.message(failure)) }
            finish(failure == nil ? "end_turn" : "error")
        }
    }

    func handle(_ event: JSONValue) {
        switch event["type"]?.stringValue {
        case "thread.started":
            threadID = event["thread_id"]?.stringValue ?? threadID
        case "item.started", "item.updated", "item.completed":
            if let workHandler { for found in work.events(fromItem: event["item"] ?? .null) { workHandler(found) } }
            item(event["item"] ?? .null, done: event["type"]?.stringValue == "item.completed")
        case "turn.completed":
            if let usage = event["usage"], let output = usage["output_tokens"]?.intValue {
                // exec's input_tokens sums every request of the turn, so it is spend, not the context size.
                updates?.yield(.usage(TokenUsage(input: usage["input_tokens"]?.intValue ?? 0, output: output, cached: usage["cached_input_tokens"]?.intValue ?? 0)))
            }
            finish("end_turn")
        case "turn.failed":
            let message = event["error"]?["message"]?.stringValue ?? failure ?? "Codex failed."
            if !answered { updates?.yield(.message(message)) }
            finish("error")
        case "error":
            // Retries announce themselves; the last word comes with turn.failed.
            failure = event["message"]?.stringValue
        default:
            break
        }
    }

    private func item(_ item: JSONValue, done: Bool) {
        guard let id = item["id"]?.stringValue else { return }
        switch item["type"]?.stringValue {
        case "agent_message":
            if done, let text = item["text"]?.stringValue, !text.isEmpty {
                answered = true
                updates?.yield(.message(text))
            }
        case "reasoning":
            if done, let text = item["text"]?.stringValue { updates?.yield(.thought(text)) }
        case "command_execution":
            let failed = (item["exit_code"]?.numberValue).map { $0 != 0 } ?? false
            updates?.yield(.tool(
                id: id, title: "shell \(String((item["command"]?.stringValue ?? "").prefix(80)))", kind: "shell",
                status: done ? (failed || item["status"]?.stringValue == "failed" ? "failed" : "completed") : "in_progress"
            ))
            let output = item["aggregated_output"]?.stringValue
            updates?.yield(.toolDetail(id: id, input: item["command"]?.stringValue, output: output?.isEmpty == false ? output : nil, changes: []))
        case "file_change":
            let paths = (item["changes"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }.map { ($0 as NSString).lastPathComponent }
            updates?.yield(.tool(id: id, title: "edit \(paths.joined(separator: ", "))", kind: "edit", status: done ? "completed" : "in_progress"))
        case "mcp_tool_call":
            updates?.yield(.tool(id: id, title: "\(item["server"]?.stringValue ?? "mcp") \(item["tool"]?.stringValue ?? "")", kind: "mcp", status: done ? "completed" : "in_progress"))
            if let input = item["arguments"].flatMap({ RunTranscript.input(of: $0, subject: "") }) {
                updates?.yield(.toolDetail(id: id, input: input, output: nil, changes: []))
            }
        case "web_search":
            updates?.yield(.tool(id: id, title: "search \(item["query"]?.stringValue ?? "")", kind: "search", status: done ? "completed" : "in_progress"))
        case "todo_list":
            let entries = (item["items"]?.arrayValue ?? []).map { "[\($0["completed"] == .bool(true) ? "completed" : "pending")] \($0["text"]?.stringValue ?? "")" }
            updates?.yield(.plan(entries))
        case "error":
            failure = item["message"]?.stringValue
        default:
            break
        }
    }

    private func finish(_ reason: String) {
        updates?.yield(.finished(reason))
        updates?.finish()
        updates = nil
    }
}
