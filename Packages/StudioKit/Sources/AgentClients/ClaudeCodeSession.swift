import AgentKit
import Environments
import Foundation

/// A coding agent AI Studio talks to while it works on prompts: an ACP agent, or a command-line agent driven
/// through its own programmatic mode.
public protocol CodingAgentSession: Actor {
    func prompt(_ text: String) throws -> AsyncStream<AgentUpdate>
    func cancel() async throws
    func close()
}

extension ExternalAgentSession: CodingAgentSession {}

/// Claude Code's own command line, as it comes in a Docker Sandbox's `claude` kit: `claude -p` with stream-json
/// in and out. One process serves the whole conversation, so Claude remembers the earlier turns.
public actor ClaudeCodeSession: CodingAgentSession {
    private let channel: any ByteChannel
    private var buffer = Data()
    private var updates: AsyncStream<AgentUpdate>.Continuation?
    private var answered = false
    public private(set) var sessionID: String?
    public private(set) var model: String?

    /// The command line. `bypassPermissions` lets Claude act without asking, which only a sandbox allows.
    public static func command(skipPermissions: Bool) -> String {
        "claude -p --input-format stream-json --output-format stream-json --verbose"
            + (skipPermissions ? " --permission-mode bypassPermissions" : "")
    }

    public init(launch: ProcessLaunch) throws {
        channel = try ProcessChannel(launch)
        Task { await self.read() }
    }

    public func prompt(_ text: String) throws -> AsyncStream<AgentUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: AgentUpdate.self)
        updates?.finish()
        updates = continuation
        answered = false
        let message: JSONValue = .object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": .array([.object(["type": .string("text"), "text": .string(text)])])]),
        ])
        try send(message)
        return stream
    }

    /// Asks Claude to stop the turn; it ends with a `result`.
    public func cancel() throws {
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
        for await chunk in channel.incoming {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard line.first == UInt8(ascii: "{"), let event = try? JSONValue(json: Data(line)) else { continue }
                handle(event)
            }
        }
        finish("ended")
    }

    func handle(_ event: JSONValue) {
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
                    let name = block["name"]?.stringValue ?? "tool"
                    let title = Self.title(name, block["input"] ?? .null)
                    updates?.yield(.tool(id: id, title: fromSubagent ? "↳ " + title : title, kind: name, status: "in_progress"))
                default:
                    break
                }
            }
        case "user":
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_result" {
                guard let id = block["tool_use_id"]?.stringValue else { continue }
                updates?.yield(.tool(id: id, title: nil, kind: nil, status: block["is_error"] == .bool(true) ? "failed" : "completed"))
            }
        case "result":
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
