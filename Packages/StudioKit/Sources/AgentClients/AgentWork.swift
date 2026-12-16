import AgentKit
import Foundation

/// Work an agent's program started beside its own: a subagent, a command left running in the background, a
/// workflow of agents. Each is shown as it goes — what it was asked, what it does now, its steps, its answer — so the
/// user sees who works and on what, during the agent's turn and after it (the user, 2026-12-16: after a Workflow
/// started nobody could tell what ran).
public struct AgentWork: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case subagent
        case command
        case workflow
    }

    public enum Outcome: String, Sendable, Equatable {
        case completed
        case failed
        case stopped
    }

    /// The engine's id of the call that started it: a tool call's (Claude Code), the spawned thread's (Codex).
    public let id: String
    public var kind: Kind
    /// What it is for, in a few words: the subagent's description, the command's.
    public var title: String
    /// What it was asked: the subagent's prompt, the command line.
    public var prompt: String
    /// The kind of subagent, where the engine names one (`general-purpose`, `Explore`).
    public var agentType: String?
    public var model: String?

    public init(id: String, kind: Kind, title: String, prompt: String = "", agentType: String? = nil, model: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.prompt = prompt
        self.agentType = agentType
        self.model = model
    }
}

/// What comes of such work, in the order it happens. `started` may come again with more known about it.
public enum AgentWorkEvent: Sendable, Equatable {
    case started(AgentWork)
    /// What it does now, in the engine's words: "Running Count entries in the folder".
    case activity(id: String, String)
    /// A tool call it made.
    case step(id: String, String)
    /// The tokens it has taken so far, all told, and its tool calls, where the engine counts them.
    case spent(id: String, tokens: Int, tools: Int?)
    case ended(id: String, AgentWork.Outcome, report: String?)

    public var workID: String {
        switch self {
        case .started(let work): work.id
        case .activity(let id, _), .step(let id, _), .spent(let id, _, _), .ended(let id, _, _): id
        }
    }
}

/// Claude Code's background work as `claude -p --output-format stream-json` tells it: `task_started`,
/// `task_progress`, `task_updated` and `task_notification` system events, and its subagents' own messages, which
/// name the call that started them in `parent_tool_use_id`.
public struct ClaudeWorkReader: Sendable {
    /// The task's id to the tool call that started it: later events name only the task.
    private var calls: [String: String] = [:]
    /// Calls known to start work, so their subagents' steps are told and their results end them.
    private var open: Set<String> = []
    /// Agent calls whose result is the subagent's answer (not launched in the background).
    private var awaited: Set<String> = []

    public init() {}

    public mutating func events(from event: JSONValue) -> [AgentWorkEvent] {
        switch event["type"]?.stringValue {
        case "system":
            return system(event)
        case "assistant":
            var found: [AgentWorkEvent] = []
            let parent = event["parent_tool_use_id"]?.stringValue
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_use" {
                let name = block["name"]?.stringValue ?? "tool"
                let input = block["input"] ?? .null
                if let parent, open.contains(parent) {
                    found.append(.step(id: parent, Self.step(name, input)))
                }
                // An Agent call is a subagent from its first word: its description and prompt are in its input.
                if Self.agentTools.contains(name), let id = block["id"]?.stringValue {
                    open.insert(id)
                    // A workflow always runs in the background: its call's result is that it started, not its end.
                    if name != "Workflow" { awaited.insert(id) }
                    found.append(.started(AgentWork(id: id, kind: name == "Workflow" ? .workflow : .subagent,
                                                     title: input["description"]?.stringValue ?? name,
                                                     prompt: input["prompt"]?.stringValue ?? input["script"]?.stringValue ?? "",
                                                     agentType: input["subagent_type"]?.stringValue, model: input["model"]?.stringValue)))
                }
            }
            return found
        case "user":
            // A subagent that ran within the turn answers in its call's result; one sent to the background says so
            // there and answers later, in a task notification.
            var found: [AgentWorkEvent] = []
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_result" {
                guard let id = block["tool_use_id"]?.stringValue, awaited.contains(id) else { continue }
                if event["tool_use_result"]?["isAsync"] == .bool(true) || event["tool_use_result"]?["status"]?.stringValue == "async_launched" {
                    awaited.remove(id)
                    continue
                }
                awaited.remove(id)
                open.remove(id)
                let failed = block["is_error"] == .bool(true)
                found.append(.ended(id: id, failed ? .failed : .completed, report: Self.text(of: block["content"])))
            }
            return found
        default:
            return []
        }
    }

    private mutating func system(_ event: JSONValue) -> [AgentWorkEvent] {
        let task = event["task_id"]?.stringValue
        switch event["subtype"]?.stringValue {
        case "task_started":
            guard let task else { return [] }
            let id = event["tool_use_id"]?.stringValue ?? task
            calls[task] = id
            open.insert(id)
            let type = event["task_type"]?.stringValue ?? ""
            let kind: AgentWork.Kind = type.contains("bash") || type.contains("shell") ? .command : type.contains("workflow") ? .workflow : .subagent
            // A subagent that runs in the background answers in its notification, not in its call's result.
            if event["is_backgrounded"] == .bool(true) { awaited.remove(id) }
            return [.started(AgentWork(id: id, kind: kind, title: event["description"]?.stringValue ?? type,
                                       prompt: event["prompt"]?.stringValue ?? event["command"]?.stringValue ?? "",
                                       agentType: event["subagent_type"]?.stringValue))]
        case "task_progress":
            guard let id = event["tool_use_id"]?.stringValue ?? task.flatMap({ calls[$0] }) else { return [] }
            var found: [AgentWorkEvent] = []
            if let activity = event["description"]?.stringValue, !activity.isEmpty { found.append(.activity(id: id, activity)) }
            if let tokens = event["usage"]?["total_tokens"]?.intValue {
                found.append(.spent(id: id, tokens: tokens, tools: event["usage"]?["tool_uses"]?.intValue))
            }
            return found
        case "task_notification":
            guard let id = event["tool_use_id"]?.stringValue ?? task.flatMap({ calls[$0] }) else { return [] }
            open.remove(id)
            awaited.remove(id)
            return [.ended(id: id, Self.outcome(event["status"]?.stringValue), report: event["summary"]?.stringValue)]
        case "task_updated":
            // Only its end matters here, when no notification brings it.
            guard let task, let id = calls[task], open.contains(id),
                  let status = event["patch"]?["status"]?.stringValue, ["failed", "killed", "stopped", "cancelled"].contains(status) else { return [] }
            open.remove(id)
            return [.ended(id: id, Self.outcome(status), report: nil)]
        default:
            return []
        }
    }

    /// The tools that start a subagent.
    static let agentTools: Set<String> = ["Agent", "Task", "Workflow"]

    static func outcome(_ status: String?) -> AgentWork.Outcome {
        switch status {
        case "completed", "success", nil: .completed
        case "killed", "stopped", "cancelled", "interrupted": .stopped
        default: .failed
        }
    }

    /// "Bash ls -1 | wc -l", "Read Sources/App.swift".
    static func step(_ name: String, _ input: JSONValue) -> String {
        let subject = ["description", "command", "file_path", "path", "pattern", "url", "query"].lazy
            .compactMap { input[$0]?.stringValue }.first { !$0.isEmpty }
        return subject.map { "\(name) \($0)" } ?? name
    }

    static func text(of content: JSONValue?) -> String? {
        if let text = content?.stringValue { return text }
        let joined = (content?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

/// The same for Claude Code over ACP: its `_meta.claudeCode` names each call's tool and, for a subagent's own calls,
/// the call that started it; the subagent hands its answer back with `SubagentHandback`.
public struct ACPWorkReader: Sendable {
    private var open: Set<String> = []
    private var known: [String: AgentWork] = [:]
    /// Subagents launched in the background: their call ends at once, their work later.
    private var launched: Set<String> = []
    /// Their calls already told as steps.
    private var told: Set<String> = []

    public init() {}

    public mutating func events(from update: JSONValue) -> [AgentWorkEvent] {
        guard let kind = update["sessionUpdate"]?.stringValue, kind == "tool_call" || kind == "tool_call_update",
              let id = update["toolCallId"]?.stringValue else { return [] }
        let claude = update["_meta"]?["claudeCode"]
        let tool = claude?["toolName"]?.stringValue
        let input = update["rawInput"]
        let status = update["status"]?.stringValue
        if let parent = claude?["parentToolUseId"]?.stringValue, open.contains(parent) {
            // Its answer, handed back: the subagent is done.
            if tool == "SubagentHandback" {
                guard let message = input?["message"]?.stringValue else { return [] }
                open.remove(parent)
                return [.ended(id: parent, .completed, report: message)]
            }
            // A call of its own, told once, when its input is known.
            guard input?.objectValue?.isEmpty == false, !told.contains(id) else { return [] }
            told.insert(id)
            return [.step(id: parent, ClaudeWorkReader.step(tool ?? update["title"]?.stringValue ?? "tool", input ?? .null))]
        }
        guard let tool, ClaudeWorkReader.agentTools.contains(tool) else { return [] }
        var found: [AgentWorkEvent] = []
        var work = known[id] ?? AgentWork(id: id, kind: tool == "Workflow" ? .workflow : .subagent, title: tool)
        let before = work
        if let title = input?["description"]?.stringValue, !title.isEmpty { work.title = title }
        if let prompt = input?["prompt"]?.stringValue ?? input?["script"]?.stringValue { work.prompt = prompt }
        if let type = input?["subagent_type"]?.stringValue { work.agentType = type }
        if let model = claude?["toolResponse"]?["resolvedModel"]?.stringValue ?? input?["model"]?.stringValue { work.model = model }
        if known[id] == nil || work != before {
            known[id] = work
            open.insert(id)
            found.append(.started(work))
        }
        // Run within the turn, its call's result is its answer; launched in the background, the hand-back is.
        if claude?["toolResponse"]?["isAsync"] == .bool(true) || tool == "Workflow" { launched.insert(id) }
        if status == "failed", open.contains(id) {
            open.remove(id)
            found.append(.ended(id: id, .failed, report: Self.text(update)))
        } else if status == "completed", open.contains(id), !launched.contains(id) {
            open.remove(id)
            found.append(.ended(id: id, .completed, report: Self.text(update)))
        }
        return found
    }

    static func text(_ update: JSONValue) -> String? {
        let joined = (update["content"]?.arrayValue ?? []).compactMap { $0["content"]?["text"]?.stringValue }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }
}

/// Codex's subagents, each in a thread of its own. Codex 0.174 tells them with `subAgentActivity` items — started,
/// completed — naming the thread and the agent's path (`/root/listing`), and the thread's own items are its steps and
/// its answer (`final_answer`); the schema's `collabAgentToolCall` (app-server) or `collab_tool_call` (exec), with the
/// prompt and each thread's state, is read too.
public struct CodexWorkReader: Sendable {
    /// The spawned threads, by id.
    private var threads: Set<String> = []
    private var ended: Set<String> = []
    /// Each thread's answer so far, for its end.
    private var answers: [String: String] = [:]

    public init() {}

    public func isSubagentThread(_ id: String) -> Bool { threads.contains(id) }

    /// From an item of the agent's own thread, `item/started` or `item/completed`'s, in either form.
    public mutating func events(fromItem item: JSONValue) -> [AgentWorkEvent] {
        switch item["type"]?.stringValue {
        case "subAgentActivity", "sub_agent_activity":
            guard let thread = (item["agentThreadId"] ?? item["agent_thread_id"])?.stringValue else { return [] }
            switch item["kind"]?.stringValue {
            case "started":
                guard !threads.contains(thread) else { return [] }
                threads.insert(thread)
                let path = (item["agentPath"] ?? item["agent_path"])?.stringValue ?? ""
                let name = path.split(separator: "/").last.map(String.init) ?? "Subagent"
                return [.started(AgentWork(id: thread, kind: .subagent, title: name, model: item["model"]?.stringValue))]
            case "completed":
                return end(thread, .completed, report: nil)
            case "errored", "failed":
                return end(thread, .failed, report: nil)
            case "interrupted", "shutdown":
                return end(thread, .stopped, report: nil)
            default:
                return []
            }
        case "collabAgentToolCall", "collab_tool_call":
            return collab(item)
        default:
            return []
        }
    }

    private mutating func collab(_ item: JSONValue) -> [AgentWorkEvent] {
        let tool = item["tool"]?.stringValue ?? ""
        let receivers = (item["receiverThreadIds"] ?? item["receiver_thread_ids"])?.arrayValue?.compactMap(\.stringValue) ?? []
        let states = (item["agentsStates"] ?? item["agents_states"])?.objectValue ?? [:]
        var found: [AgentWorkEvent] = []
        if tool == "spawnAgent" || tool == "spawn_agent" {
            for thread in receivers where !threads.contains(thread) {
                threads.insert(thread)
                let prompt = item["prompt"]?.stringValue ?? ""
                let title = prompt.split(separator: "\n").first.map { String($0.prefix(80)) } ?? "Subagent"
                found.append(.started(AgentWork(id: thread, kind: .subagent, title: title, prompt: prompt, model: item["model"]?.stringValue)))
            }
        }
        for (thread, state) in states where threads.contains(thread) {
            let message = state["message"]?.stringValue
            switch state["status"]?.stringValue {
            case "completed", "shutdown": found += end(thread, .completed, report: message)
            case "errored", "notFound": found += end(thread, .failed, report: message)
            case "interrupted": found += end(thread, .stopped, report: message)
            default:
                if let message, !message.isEmpty, !ended.contains(thread) { found.append(.activity(id: thread, message)) }
            }
        }
        return found
    }

    private mutating func end(_ thread: String, _ outcome: AgentWork.Outcome, report: String?) -> [AgentWorkEvent] {
        guard threads.contains(thread), !ended.contains(thread) else { return [] }
        ended.insert(thread)
        return [.ended(id: thread, outcome, report: report ?? answers[thread])]
    }

    /// An item of a spawned thread: its commands and edits are its steps, its words what it does now and, at the
    /// last, its answer.
    public mutating func events(inThread thread: String, item: JSONValue, completed: Bool) -> [AgentWorkEvent] {
        guard threads.contains(thread), !ended.contains(thread) else { return [] }
        switch item["type"]?.stringValue {
        case "agentMessage", "agent_message":
            guard completed, let text = item["text"]?.stringValue, !text.isEmpty else { return [] }
            if item["phase"]?.stringValue == "final_answer" { answers[thread] = text }
            return [.activity(id: thread, String(text.prefix(200)))]
        case "commandExecution", "command_execution":
            guard !completed else { return [] }
            return [.step(id: thread, "Bash " + Self.command(item["command"]?.stringValue ?? ""))]
        case "fileChange", "file_change":
            guard !completed else { return [] }
            let paths = (item["changes"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue }
            return [.step(id: thread, "Edit " + paths.joined(separator: ", "))]
        case "mcpToolCall", "mcp_tool_call":
            guard !completed else { return [] }
            return [.step(id: thread, item["tool"]?.stringValue ?? "tool")]
        case "webSearch", "web_search":
            guard !completed else { return [] }
            return [.step(id: thread, "Search " + (item["query"]?.stringValue ?? ""))]
        default:
            return []
        }
    }

    /// `/bin/zsh -lc 'ls | wc -l'` as `ls | wc -l`.
    static func command(_ line: String) -> String {
        guard let match = line.wholeMatch(of: /\/bin\/(?:ba|z)?sh -l?c '(.*)'/) else { return line }
        return String(match.1)
    }
}
