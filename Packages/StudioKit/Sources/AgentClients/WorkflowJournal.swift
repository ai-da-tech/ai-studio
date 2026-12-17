import AgentKit
import Foundation

/// A Claude Code workflow followed through what it writes on disk, for engines that tell nothing of it as it goes —
/// Claude Code over ACP: its adapter reports a workflow's progress only to JetBrains' own client, so AI Studio learned
/// that a workflow started and nothing more, and showed it "Working" for good (the user, 2026-12-17).
///
/// The run's folder (`transcriptDir`, which the Workflow call's result names) holds `journal.jsonl` — each agent
/// started, with its label and phase, and its result — and each agent's own transcript, `agent-<id>.jsonl`, whose
/// tool calls are its steps; when the run is over, completed or killed, its record lands in the session's
/// `workflows/<run>.json`, with its status and the agents' final state.
public struct WorkflowJournal: Sendable {
    public let folder: URL
    private var phases: [String]
    private var agents: [String: WorkflowProgress.Agent] = [:]
    private var order: [String] = []
    /// How far each agent's transcript has been read, so each read takes only what was added.
    private var offsets: [String: UInt64] = [:]

    public init(folder: URL, phases: [String] = []) {
        self.folder = folder
        self.phases = phases
    }

    /// The run's record once it is over: `<session>/workflows/<run>.json`.
    public var record: URL {
        folder.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "workflows").appending(path: folder.lastPathComponent + ".json")
    }

    public struct Reading: Sendable, Equatable {
        public var progress: WorkflowProgress
        /// Set once the run is over.
        public var ended: AgentWork.Outcome?
        public var report: String?
    }

    /// What the run's files say now.
    public mutating func read() -> Reading {
        if let data = try? Data(contentsOf: record), let run = try? JSONValue(json: data) {
            return finished(run)
        }
        readJournal()
        for id in order where agents[id]?.state == .working { readTranscript(of: id) }
        return Reading(progress: WorkflowProgress(phases: phases, agents: order.compactMap { agents[$0] }))
    }

    private func finished(_ run: JSONValue) -> Reading {
        var progress = WorkflowProgress.parse(run["workflowProgress"]) ?? WorkflowProgress(phases: phases, agents: order.compactMap { agents[$0] })
        if progress.phases.isEmpty { progress.phases = phases }
        let outcome = ClaudeWorkReader.outcome(run["status"]?.stringValue)
        // Agents still at work when it was stopped stopped with it.
        if outcome != .completed {
            for at in progress.agents.indices where progress.agents[at].state == .working || progress.agents[at].state == .queued {
                progress.agents[at].state = .stopped
            }
        }
        var report = run["summary"]?.stringValue ?? ""
        if let error = run["error"]?.stringValue, !error.isEmpty { report += (report.isEmpty ? "" : "\n") + error }
        if let result = run["result"], result != .null {
            let text = result.stringValue ?? String(decoding: result.json(), as: UTF8.self)
            report += (report.isEmpty ? "" : "\n\n") + String(text.prefix(4000))
        }
        return Reading(progress: progress, ended: outcome, report: report.isEmpty ? nil : report)
    }

    private mutating func readJournal() {
        guard let text = try? String(contentsOf: folder.appending(path: "journal.jsonl"), encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            guard let entry = try? JSONValue(json: Data(line.utf8)), let id = entry["agentId"]?.stringValue else { continue }
            let type = entry["type"]?.stringValue ?? ""
            if agents[id] == nil {
                order.append(id)
                agents[id] = WorkflowProgress.Agent(index: order.count, label: entry["label"]?.stringValue ?? id,
                                                    phase: entry["phase"]?.stringValue, state: .working,
                                                    model: Self.model(of: id, in: folder))
            }
            guard var agent = agents[id] else { continue }
            switch type {
            case "result":
                guard agent.state == .working else { continue }
                agent.state = .done
                agent.result = entry["result"]?.stringValue.map { String($0.prefix(300)) }
                agent.endedAt = agent.lastNewsAt ?? .now
            case let type where type.contains("error") || type.contains("fail"):
                guard agent.state == .working else { continue }
                agent.state = .failed
                agent.result = (entry["error"] ?? entry["message"])?.stringValue
                agent.endedAt = agent.lastNewsAt ?? .now
            default:
                if let label = entry["label"]?.stringValue { agent.label = label }
                if let phase = entry["phase"]?.stringValue {
                    agent.phase = phase
                    if !phases.contains(phase) { phases.append(phase) }
                }
            }
            agents[id] = agent
        }
    }

    /// The agent's steps since the last read: its tool calls, and when it last wrote anything.
    private mutating func readTranscript(of id: String) {
        let file = folder.appending(path: "agent-\(id).jsonl")
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        let offset = offsets[id] ?? 0
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty,
              let last = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        // Only whole lines: the rest is read when it is finished.
        offsets[id] = offset + UInt64(last - data.startIndex + 1)
        guard var agent = agents[id] else { return }
        for line in data[data.startIndex...last].split(separator: UInt8(ascii: "\n")) {
            guard let entry = try? JSONValue(json: Data(line)) else { continue }
            if let stamp = entry["timestamp"]?.stringValue, let at = Self.timestamp(stamp) {
                if agent.startedAt == nil { agent.startedAt = at }
                agent.lastNewsAt = at
            }
            guard entry["type"]?.stringValue == "assistant" else { continue }
            for block in entry["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_use" {
                agent.lastStep = ClaudeWorkReader.step(block["name"]?.stringValue ?? "tool", block["input"] ?? .null)
                agent.toolCalls = (agent.toolCalls ?? 0) + 1
            }
        }
        agents[id] = agent
    }

    static func model(of id: String, in folder: URL) -> String? {
        guard let data = try? Data(contentsOf: folder.appending(path: "agent-\(id).meta.json")),
              let meta = try? JSONValue(json: data) else { return nil }
        return meta["model"]?.stringValue
    }

    static func timestamp(_ text: String) -> Date? {
        try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
