import AgentKit
import Orchestration
import StudioArt
import SwiftUI

/// One who helped the agent in a conversation: a subagent it started, or a colleague it asked with `ask_agent` —
/// what it was given, on which model, how long, how many tokens, its steps and what it said back.
struct AgentHelper: Identifiable, Equatable {
    enum Kind: Equatable { case subagent, colleague }

    let id: UUID
    let kind: Kind
    /// The job's title, or the colleague's handle.
    let title: String
    /// What it was asked.
    let prompt: String
    /// The model, or the colleague's engine.
    var model: String
    var writes = false
    let startedAt: Date
    var endedAt: Date?
    var usage = TokenUsage(input: 0, output: 0)
    var failed = false
    var steps: [String] = []
    var report = ""

    var isRunning: Bool { endedAt == nil }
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
}

/// The agents at work on a conversation, as a map: the agent on the left, those it started or asked on the right,
/// joined by lines; the task's subtasks under them. A card opens what that one did.
struct AgentMapView: View {
    let session: AgentSession
    var subtasks: [AgentMapTask] = []
    var open: ((UUID) -> Void)?
    let close: () -> Void
    @State private var chosen: UUID?

    var body: some View {
        let helpers = session.helpers
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Agent Map").font(.title2.weight(.semibold))
                Spacer()
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                    .help("Close")
            }
            if let chosen, let helper = helpers.first(where: { $0.id == chosen }) {
                detail(helper)
            } else {
                Text(helpers.isEmpty ? "No subagents or colleagues yet in this conversation." : "\(helpers.count) helpers · click one for what it did")
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        tree(helpers)
                        if !subtasks.isEmpty { subtaskList }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 720, idealWidth: 780, minHeight: 360, idealHeight: 480)
    }

    // MARK: The tree

    private func tree(_ helpers: [AgentHelper]) -> some View {
        HStack(alignment: .center, spacing: 0) {
            rootCard
                .frame(width: 260)
            if !helpers.isEmpty {
                // Lines from the agent to each helper, as a tree's.
                Rectangle().fill(StudioColor.hairline).frame(width: 18, height: 1)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(helpers) { helper in
                        HStack(spacing: 0) {
                            Rectangle().fill(StudioColor.hairline).frame(width: 18, height: 1)
                            helperCard(helper)
                        }
                    }
                }
                .padding(.vertical, 6)
                .overlay(alignment: .leading) {
                    if helpers.count > 1 {
                        GeometryReader { geometry in
                            Rectangle().fill(StudioColor.hairline)
                                .frame(width: 1, height: max(0, geometry.size.height - 64))
                                .offset(y: 32)
                        }
                        .frame(width: 1)
                    }
                }
            }
        }
    }

    private var rootCard: some View {
        let agent = session.agent
        let spent = session.turns.reduce(TokenUsage(input: 0, output: 0)) { $0 + $1.usage }
        return card(dot: session.isRunning ? StudioColor.success : Color.secondary.opacity(0.5)) {
            Text(verbatim: "@\(agent.id)").font(.headline)
            let rules = session.policy(agent)
            let engine = session.turns.last?.engine ?? ([rules.provider.title, rules.model].filter { !$0.isEmpty }.joined(separator: " · "))
            Text(verbatim: [engine, spent.input + spent.output > 0 ? Self.tokens(spent) : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func helperCard(_ helper: AgentHelper) -> some View {
        Button { chosen = helper.id } label: {
            card(dot: helper.isRunning ? StudioColor.success : helper.failed ? StudioColor.failure : Color.secondary.opacity(0.5)) {
                HStack(spacing: 6) {
                    Image(systemName: helper.kind == .subagent ? "arrow.triangle.branch" : "bubble.left.and.bubble.right")
                        .foregroundStyle(.secondary)
                    Text(verbatim: helper.kind == .colleague ? "@\(helper.title)" : helper.title).font(.headline).lineLimit(1)
                }
                Text(verbatim: summary(helper)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card(dot: Color, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(dot).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) { content() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline))
    }

    /// "Running · 12 s · 84.1K tokens", "Failed · …", "qwen · 22 s · 29.5K tokens".
    private func summary(_ helper: AgentHelper) -> String {
        let seconds = Int((helper.endedAt ?? .now).timeIntervalSince(helper.startedAt).rounded())
        var parts = [helper.isRunning ? String(localized: "Working") : helper.failed ? String(localized: "Failed") : helper.model]
        parts.append(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
        if helper.usage.input + helper.usage.output > 0 { parts.append(Self.tokens(helper.usage)) }
        if helper.isRunning, let step = helper.steps.last { parts.append(step) }
        return parts.joined(separator: " · ")
    }

    static func tokens(_ usage: TokenUsage) -> String {
        let total = usage.input + usage.output
        return String(localized: "\(total.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))) tokens")
    }

    // MARK: Subtasks

    private var subtaskList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Subtasks").font(.headline)
            ForEach(subtasks) { task in
                Button { open?(task.id) } label: {
                    HStack(spacing: 8) {
                        Circle().fill(task.color).frame(width: 7, height: 7)
                        Text(verbatim: task.title).lineLimit(1)
                        Spacer()
                        if let agent = task.agent { Text(verbatim: "@\(agent)").foregroundStyle(.secondary) }
                        Text(task.status).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(open == nil)
            }
        }
    }

    // MARK: One helper

    private func detail(_ helper: AgentHelper) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { chosen = nil } label: { Label("All Agents", systemImage: "chevron.left") }
                .buttonStyle(.borderless)
            HStack(spacing: 8) {
                Text(verbatim: helper.kind == .colleague ? "@\(helper.title)" : helper.title).font(.headline)
                if helper.writes { Text("Changes files").font(.caption).foregroundStyle(StudioColor.waiting) }
                Spacer()
                Text(verbatim: summary(helper)).font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    section("Asked") { Text(verbatim: helper.prompt).textSelection(.enabled) }
                    if !helper.steps.isEmpty {
                        section("Steps (\(helper.steps.count))") {
                            ForEach(Array(helper.steps.enumerated()), id: \.offset) { _, step in
                                Text(verbatim: step).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    section(helper.isRunning ? "Answer — still working" : "Answer") {
                        Text(verbatim: helper.report.isEmpty ? "—" : helper.report).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}
