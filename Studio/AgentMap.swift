import AgentKit
import Orchestration
import StudioArt
import SwiftUI

/// One who helped the agent in a conversation: a subagent it started, or a colleague it asked with `ask_agent` —
/// what it was given, on which model, how long, how many tokens, its steps and what it said back.
struct AgentHelper: Identifiable, Equatable {
    /// A subagent (AI Studio's own or the agent's program's), a colleague asked, a command the program left running
    /// in the background, a workflow of agents.
    enum Kind: Equatable { case subagent, colleague, command, workflow }

    let id: UUID
    var kind: Kind
    /// The job's title, or the colleague's handle.
    var title: String
    /// What it was asked.
    var prompt: String
    /// The model, or the colleague's engine.
    var model: String
    var writes = false
    let startedAt: Date
    var endedAt: Date?
    var usage = TokenUsage(input: 0, output: 0)
    var failed = false
    /// Stopped before it ended: by the user, or with the program it ran in.
    var stopped = false
    var steps: [String] = []
    var report = ""
    /// What it does now, as its program says.
    var activity: String?

    var isRunning: Bool { endedAt == nil }

    var symbol: String {
        switch kind {
        case .subagent: "arrow.triangle.branch"
        case .colleague: "bubble.left.and.bubble.right"
        case .command: "terminal"
        case .workflow: "point.3.connected.trianglepath.dotted"
        }
    }
}

extension Array where Element == AgentHelper {
    /// A subagent's progress, as it comes.
    mutating func apply(_ progress: SubagentTool.Progress) {
        switch progress {
        case .started(let id, let title, let prompt, let model, let writes):
            append(AgentHelper(id: id, kind: .subagent, title: title, prompt: prompt, model: model, writes: writes, startedAt: .now))
        case .step(let id, let step):
            change(id) { $0.steps.append(step) }
        case .spent(let id, let usage):
            change(id) { $0.usage = $0.usage + usage }
        case .ended(let id, let failed, let report):
            change(id) { $0.endedAt = .now; $0.failed = failed; $0.report = report }
        }
    }

    mutating func change(_ id: UUID, _ edit: (inout AgentHelper) -> Void) {
        if let index = lastIndex(where: { $0.id == id }) { edit(&self[index]) }
    }

    /// The colleague `handle` still answering, the latest asked.
    func asking(_ handle: String) -> UUID? {
        last { $0.kind == .colleague && $0.title == handle && $0.isRunning }?.id
    }
}

/// Who else works on the task: a subtask's agent and status.
struct AgentMapTask: Identifiable {
    let id: UUID
    let title: String
    let agent: String?
    let status: LocalizedStringKey
    let color: Color
    var isDone = false
}

/// The agents at work on a conversation, as Claude Code shows them under its prompt (the user, 2026-12-14): a line
/// over the message field — the agent and what it does, its subagents and colleagues, the task's subtasks, the
/// tokens — that opens into a panel of them; a helper unfolds into what it was asked, its steps and its answer.
struct AgentDock: View {
    let session: AgentSession
    var subtasks: [AgentMapTask] = []
    var open: ((UUID) -> Void)?
    @State private var unfolded: UUID?

    /// A turn past this many tokens is flagged as it runs (the user, 2026-12-14: one turn spent 15 million).
    static let costlyTurn = 2_000_000

    /// Whether there's anything to show: an agent at work, a helper or a subtask.
    static func shows(_ session: AgentSession, subtasks: [AgentMapTask]) -> Bool {
        session.isRunning || !session.helpers.isEmpty || !subtasks.isEmpty
    }

    var body: some View {
        let expanded = session.showsAgents
        VStack(spacing: 0) {
            bar(expanded: expanded)
            if expanded {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                panel
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .background(StudioColor.pane.opacity(0.9), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(StudioColor.hairline))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.snappy(duration: 0.25), value: expanded)
        .animation(.snappy(duration: 0.2), value: unfolded)
    }

    // MARK: The line

    private func bar(expanded: Bool) -> some View {
        Button {
            session.showsAgents.toggle()
        } label: {
            HStack(spacing: 10) {
                WorkDot(working: session.isRunning && session.approval == nil, failed: false, waiting: session.approval != nil)
                Text(verbatim: "@\(session.agent.id)").fontWeight(.semibold)
                Text(verbatim: activity).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                let helpers = session.helpers
                if !helpers.isEmpty {
                    let working = helpers.filter(\.isRunning).count
                    chip(symbol: "arrow.triangle.branch", tint: working > 0 ? StudioColor.accent : nil,
                         text: working > 0 ? String(localized: "\(working) of \(helpers.count) agents working") : String(localized: "\(helpers.count) agents"))
                }
                if !subtasks.isEmpty {
                    let done = subtasks.filter(\.isDone).count
                    chip(symbol: "checklist", tint: done == subtasks.count ? StudioColor.success : nil,
                         text: String(localized: "\(done)/\(subtasks.count) tasks"))
                }
                if let turn = session.turns.last?.usage, session.isRunning, turn.input + turn.output >= Self.costlyTurn {
                    // Each step sends the whole conversation again: a long turn grows dearer with every step.
                    chip(symbol: "exclamationmark.triangle.fill", tint: StudioColor.waiting,
                         text: String(localized: "This turn: \(AgentMapFormat.tokens(turn))"))
                        .help("A long turn: every step sends the whole conversation again, so each costs more than the last. Stop it, or compact the conversation, if it has gone astray.")
                }
                // The task's tokens are the header's and the panel's: not a third time here (an audit, 2026-12-16).
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Hide the agents" : "Show the agents at work: subagents, colleagues and subtasks")
        .accessibilityLabel("Agents")
    }

    private func chip(symbol: String, tint: Color?, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.small)
            Text(verbatim: text).monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(tint ?? .secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background((tint ?? Color.secondary).opacity(0.12), in: Capsule())
        .fixedSize()
    }

    /// "Working · read_file Studio/AgentSession.swift", "Waiting for your approval", "Done".
    private var activity: String {
        if session.approval != nil { return String(localized: "Waiting for your approval") }
        guard session.isRunning else { return session.turns.isEmpty ? String(localized: "Idle") : String(localized: "Finished") }
        if let step = session.turns.last?.transcript.steps.last(where: { $0.state == .running }) ?? session.turns.last?.transcript.steps.last {
            return String(localized: "Working") + " · " + (step.subject.isEmpty ? step.tool : "\(step.tool) \(step.subject)")
        }
        return String(localized: "Thinking…")
    }

    // MARK: The panel

    private var panel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if session.helpers.isEmpty && subtasks.isEmpty {
                    Text("No subagents, colleagues or subtasks yet: they show here as the agent starts them.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !session.helpers.isEmpty {
                    group("Agents") {
                        ForEach(session.helpers) { helper in helperRow(helper) }
                    }
                }
                if !subtasks.isEmpty {
                    group("Subtasks") {
                        ForEach(subtasks) { task in subtaskRow(task) }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func group(_ title: LocalizedStringKey, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                .padding(.leading, 4)
            VStack(spacing: 2) { rows() }
        }
    }

    private func helperRow(_ helper: AgentHelper) -> some View {
        let isOpen = unfolded == helper.id
        return VStack(alignment: .leading, spacing: 0) {
            Button { unfolded = isOpen ? nil : helper.id } label: {
                HStack(spacing: 10) {
                    WorkDot(working: helper.isRunning, failed: helper.failed)
                    Image(systemName: helper.symbol)
                        .foregroundStyle(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: helper.kind == .colleague ? "@\(helper.title)" : helper.title).fontWeight(.medium).lineLimit(1)
                        // What it does now, while it works: the program's words, else its last step.
                        if helper.isRunning, let now = helper.activity ?? helper.steps.last {
                            Text(verbatim: now).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if helper.writes {
                        Text("Changes files").font(.caption).foregroundStyle(StudioColor.waiting)
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: AgentMapFormat.summary(helper)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .font(.callout)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowButtonStyle(selected: isOpen))
            if isOpen { detail(helper).padding(.leading, 42).padding(.trailing, 8).padding(.bottom, 8) }
        }
    }

    private func detail(_ helper: AgentHelper) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !helper.prompt.isEmpty {
                section(helper.kind == .command ? "Command" : "Asked") {
                    Text(verbatim: helper.prompt).textSelection(.enabled).lineLimit(12)
                }
            }
            if !helper.steps.isEmpty {
                section("Steps (\(helper.steps.count))") {
                    ForEach(Array(helper.steps.suffix(8).enumerated()), id: \.offset) { _, step in
                        Text(verbatim: step).font(.code()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            section(helper.isRunning ? "Answer — still working" : helper.kind == .command ? "Result" : "Answer") {
                Text(verbatim: helper.report.isEmpty ? (helper.stopped ? String(localized: "Stopped before it answered.") : "—") : helper.report)
                    .textSelection(.enabled)
            }
            if !helper.model.isEmpty {
                Text(verbatim: helper.model).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func subtaskRow(_ task: AgentMapTask) -> some View {
        Button { open?(task.id) } label: {
            HStack(spacing: 10) {
                Circle().fill(task.color).frame(width: 8, height: 8)
                Text(verbatim: task.title).lineLimit(1)
                Spacer(minLength: 8)
                if let agent = task.agent { Text(verbatim: "@\(agent)").foregroundStyle(.secondary) }
                Text(task.status)
                    .font(.caption)
                    .foregroundStyle(task.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(task.color.opacity(0.14), in: Capsule())
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle(selected: false))
        .disabled(open == nil)
    }
}

/// A row that lights under the pointer, as the sidebar's do.
private struct RowButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.primary.opacity(configuration.isPressed ? 0.1 : selected || hovering ? 0.05 : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovering = $0 }
    }
}

/// Green and pulsing while at work, red once failed, grey otherwise.
struct WorkDot: View {
    let working: Bool
    let failed: Bool
    /// Waiting for the user's approval: the colour of a task waiting for them.
    var waiting = false

    var body: some View {
        // The task's colours: at work is Running's accent, waiting is Waiting for You's — green is Done's, and an
        // agent at work in green beside a task waiting for the user read as two states at once (an audit, 2026-12-16).
        let color = waiting ? StudioColor.waiting : working ? StudioColor.accent : failed ? StudioColor.failure : Color.secondary.opacity(0.5)
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .background {
                if working {
                    PulseRing(color: color, scale: 2.4)
                }
            }
    }
}

enum AgentMapFormat {
    /// "Working · 12 s · 84.1K tokens · read_file …", "Failed · …", "qwen · 22 s · 29.5K tokens".
    static func summary(_ helper: AgentHelper) -> String {
        let seconds = Int((helper.endedAt ?? .now).timeIntervalSince(helper.startedAt).rounded())
        var parts = [helper.isRunning ? String(localized: "Working") : helper.failed ? String(localized: "Failed")
                     : helper.stopped ? String(localized: "Stopped") : String(localized: "Done")]
        parts.append(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
        if helper.usage.input + helper.usage.output > 0 { parts.append(tokens(helper.usage)) }
        return parts.joined(separator: " · ")
    }

    static func tokens(_ usage: TokenUsage) -> String {
        let total = usage.input + usage.output
        return String(localized: "\(total.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))) tokens")
    }
}
