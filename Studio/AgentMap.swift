import AgentClients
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
    /// A workflow's phases and agents, as its program tells them or its files show.
    var workflow: WorkflowProgress?
    /// When its program last told anything of it: one at work that says nothing for long may hang.
    var lastNewsAt: Date?

    var isRunning: Bool { endedAt == nil }
    /// At work, and awaited: a subagent, a workflow or a command that ends by itself, not a server or a watcher.
    var keepsTaskAtWork: Bool {
        isRunning && !(kind == .command && AgentWork.runsUntilStopped(prompt + " " + title))
    }

    /// When anything of it was last heard of.
    var lastHeard: Date {
        [lastNewsAt, workflow?.lastNewsAt].compactMap(\.self).max() ?? startedAt
    }

    /// Quiet for this long while at work: told as such, so a hung one doesn't pass for one at work.
    static let quietAfter: TimeInterval = 180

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
    static let costlyTurn = 250_000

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
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.snappy(duration: 0.25), value: expanded)
        .animation(.snappy(duration: 0.2), value: unfolded)
    }

    // MARK: The line

    private func bar(expanded: Bool) -> some View {
        Button {
            session.showsAgents.toggle()
        } label: {
            HStack(spacing: 10) {
                WorkDot(working: (session.isRunning || session.worksInBackground) && session.approval == nil, failed: false, waiting: session.approval != nil)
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
                if let turn = session.lastUsage, session.isRunning, turn.input + turn.output >= Self.costlyTurn || turn.input - turn.cached + turn.output >= 50_000 {
                    // Each step sends the whole conversation again: a long turn grows dearer with every step.
                    chip(symbol: "exclamationmark.triangle.fill", tint: StudioColor.waiting,
                         text: String(localized: "This turn: \(AgentMapFormat.tokens(turn))"))
                        .help(Text("This turn used \(shortTokens(turn.input - turn.cached + turn.output)) tokens excluding cache reads and \(shortTokens(turn.cached)) cached tokens."))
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
        // The turn is over, its subagents or workflow aren't: not finished yet (the user, 2026-12-17).
        if !session.isRunning, session.worksInBackground { return String(localized: "Working in the background") }
        guard session.isRunning else { return session.turnCount == 0 ? String(localized: "Idle") : String(localized: "Finished") }
        if let activity = session.dockActivity {
            return String(localized: "Working") + " · " + activity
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
                        // Their times go on, and one quiet too long says so, with nothing new from its program.
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            VStack(spacing: 2) {
                                ForEach(session.helpers) { helper in helperRow(helper, now: context.date) }
                            }
                            #if DEBUG
                            // `-StudioAgentMapUnfold <n>`: the n-th helper open, for a screenshot.
                            .onAppear {
                                let at = UserDefaults.standard.integer(forKey: "StudioAgentMapUnfold")
                                if at > 0, at <= session.helpers.count { unfolded = session.helpers[at - 1].id }
                            }
                            #endif
                        }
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

    private func helperRow(_ helper: AgentHelper, now: Date) -> some View {
        let isOpen = unfolded == helper.id
        return VStack(alignment: .leading, spacing: 0) {
            Button { unfolded = isOpen ? nil : helper.id } label: {
                HStack(spacing: 10) {
                    WorkDot(working: helper.isRunning, failed: helper.failed)
                    Image(systemName: helper.symbol)
                        .foregroundStyle(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: helper.kind == .colleague ? "@\(helper.title)" : helper.title).fontWeight(.medium).lineLimit(1)
                        // What it does now, while it works: the program's words, else its last step — or that
                        // nothing came from it for long, which a hung one looks like.
                        if helper.isRunning {
                            let quiet = now.timeIntervalSince(helper.lastHeard)
                            if quiet >= AgentHelper.quietAfter {
                                Label(String(localized: "No news for \(AgentMapFormat.duration(quiet)): it may be stuck"), systemImage: "clock.badge.exclamationmark")
                                    .font(.caption).foregroundStyle(StudioColor.waiting).lineLimit(1)
                            } else if let doing = AgentMapFormat.doing(helper) {
                                Text(verbatim: doing).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    if helper.writes {
                        Text("Changes files").font(.caption).foregroundStyle(StudioColor.waiting)
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: AgentMapFormat.summary(helper, now: now)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .font(.callout)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowButtonStyle(selected: isOpen))
            if isOpen { detail(helper, now: now).padding(.leading, 42).padding(.trailing, 8).padding(.bottom, 8) }
        }
    }

    private func detail(_ helper: AgentHelper, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let workflow = helper.workflow, !workflow.phases.isEmpty || !workflow.agents.isEmpty {
                workflowSection(workflow, now: now)
            }
            if !helper.prompt.isEmpty {
                section(helper.kind == .command ? "Command" : helper.kind == .workflow ? "Script" : "Asked") {
                    Text(verbatim: helper.prompt).textSelection(.enabled).lineLimit(helper.kind == .workflow ? 6 : 12)
                        .font(helper.kind == .workflow ? .code() : .callout)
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

    /// A workflow's phases in order, each with the agents it started: what each does or did, and for how long.
    private func workflowSection(_ workflow: WorkflowProgress, now: Date) -> some View {
        let phases = workflow.phases + Set(workflow.agents.compactMap(\.phase)).subtracting(workflow.phases).sorted()
        let loose = workflow.agents.filter { $0.phase == nil }
        return section("Phases") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(phases.enumerated()), id: \.offset) { number, phase in
                    let agents = workflow.agents.filter { $0.phase == phase }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(number + 1). \(phase)").fontWeight(.medium)
                                .foregroundStyle(agents.isEmpty ? .tertiary : .primary)
                            if agents.isEmpty { Text("not started").font(.caption).foregroundStyle(.tertiary) }
                        }
                        ForEach(agents, id: \.index) { agent in workflowAgentRow(agent, now: now) }
                    }
                }
                ForEach(loose, id: \.index) { agent in workflowAgentRow(agent, now: now) }
            }
        }
    }

    private func workflowAgentRow(_ agent: WorkflowProgress.Agent, now: Date) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            WorkDot(working: agent.state == .working, failed: agent.state == .failed)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: agent.label).font(.code())
                    Text(verbatim: AgentMapFormat.summary(agent, now: now)).font(.caption).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if let line = AgentMapFormat.line(agent, now: now) {
                    Text(verbatim: line.text).font(.caption).lineLimit(2).truncationMode(.middle)
                        .foregroundStyle(line.quiet ? StudioColor.waiting : Color.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.leading, 12)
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
    static func summary(_ helper: AgentHelper, now: Date = .now) -> String {
        let seconds = Int((helper.endedAt ?? now).timeIntervalSince(helper.startedAt).rounded())
        var parts = [helper.isRunning ? String(localized: "Working") : helper.failed ? String(localized: "Failed")
                     : helper.stopped ? String(localized: "Stopped") : String(localized: "Done")]
        parts.append(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
        if helper.usage.input + helper.usage.output > 0 { parts.append(tokens(helper.usage)) }
        return parts.joined(separator: " · ")
    }

    /// What a helper at work does now: a workflow's phase and its latest agent's step — "Review · 2 working ·
    /// review:bugs — Bash swift test" — else its program's words or its last step.
    static func doing(_ helper: AgentHelper) -> String? {
        if let workflow = helper.workflow {
            let working = workflow.agents.filter(\.isWorking)
            guard let phase = workflow.currentPhase ?? workflow.phases.first else { return helper.activity }
            var parts = [phase]
            if working.count > 1 { parts.append(String(localized: "\(working.count) working")) }
            if let latest = working.max(by: { ($0.lastNewsAt ?? .distantPast) < ($1.lastNewsAt ?? .distantPast) }) {
                parts.append(latest.lastStep.map { "\(latest.label) — \($0)" } ?? latest.label)
            } else if workflow.agents.isEmpty {
                parts.append(String(localized: "Starting…"))
            }
            return parts.joined(separator: " · ")
        }
        return helper.activity ?? helper.steps.last
    }

    /// A workflow's agent: "Working · 4m 12s · 18 calls", "Done · 52s · 31.2K tokens".
    static func summary(_ agent: WorkflowProgress.Agent, now: Date) -> String {
        var parts = [state(agent.state)]
        if let started = agent.startedAt {
            parts.append(duration((agent.endedAt ?? (agent.state == .working ? now : agent.lastNewsAt ?? now)).timeIntervalSince(started)))
        }
        if let calls = agent.toolCalls, calls > 0 { parts.append(String(localized: "\(calls) calls")) }
        if let tokens = agent.tokens, tokens > 0 { parts.append(Self.tokens(TokenUsage(input: tokens, output: 0))) }
        return parts.joined(separator: " · ")
    }

    /// Under a workflow's agent: its last step while it works — or how long it has said nothing —, its answer after.
    static func line(_ agent: WorkflowProgress.Agent, now: Date) -> (text: String, quiet: Bool)? {
        if agent.state == .working, let heard = agent.lastNewsAt ?? agent.startedAt, now.timeIntervalSince(heard) >= AgentHelper.quietAfter {
            return (String(localized: "No news for \(duration(now.timeIntervalSince(heard))): it may be stuck"), true)
        }
        if agent.state == .working || agent.result == nil { return agent.lastStep.map { ($0, false) } }
        return agent.result.map { ($0.replacingOccurrences(of: "\n", with: " "), false) }
    }

    static func state(_ state: WorkflowProgress.Agent.State) -> String {
        switch state {
        case .queued: String(localized: "Queued")
        case .working: String(localized: "Working")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        case .stopped: String(localized: "Stopped")
        }
    }

    /// "52s", "4m 12s", "1h 5m".
    static func duration(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded()))
        let units: Set<Duration.UnitsFormatStyle.Unit> = whole >= 3600 ? [.hours, .minutes] : [.minutes, .seconds]
        return Duration.seconds(whole).formatted(.units(allowed: units, width: .narrow))
    }

    static func tokens(_ usage: TokenUsage) -> String {
        let total = usage.input + usage.output
        return String(localized: "\(total.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))) tokens")
    }
}
