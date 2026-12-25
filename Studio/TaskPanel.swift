import Orchestration
import Store
import StudioArt
import SwiftUI

/// A task's side panel (docs/DESIGN.md): who took part — the agents that answered on it, were handed it or spent on
/// it as subagents, with their turns and tokens, the one that has it now first — then what the task spent.
struct TaskPanel: View {
    let task: ProjectTask
    let workspace: TaskWorkspace
    @AppStorage("usage.includeCache") private var includeCache = false
    @State private var ratesAnswers = false
    @State private var snapshot: Result<Snapshot, Error>?

    private struct Snapshot: Sendable {
        let spend: [AgentSpend]
        let tasks: [ProjectTask]
        let records: [UsageRecord]
        let answers: Int
    }

    private struct Refresh: Equatable {
        let id: UUID
        let version: Int
        let entries: Int
    }

    /// One agent's part in the task.
    struct Part: Identifiable, Equatable {
        let agentID: String
        var turns = 0
        /// Tokens without those read back from the prompt cache: what the agent's work cost anew.
        var tokens = 0
        /// Tokens read back from the prompt cache, at about a tenth of the price.
        var cached = 0
        var last: Date?
        var id: String { agentID }
    }

    /// The task's agents: the one that has it first, then by when they last did something on it — those that only
    /// spent as subagents, or were handed it without a turn yet, after.
    static func parts(entries: [TaskEntry], spend: [AgentSpend], assignee: String?, includeCache: Bool = false) -> [Part] {
        var parts: [String: Part] = [:]
        for entry in entries {
            switch entry.kind {
            case .turn(let agent, _, _, _, _, _):
                parts[agent, default: Part(agentID: agent)].turns += 1
                parts[agent]?.last = entry.at
            case .handOff(let from, let to, _):
                for agent in [from, to].compactMap(\.self) where parts[agent] == nil { parts[agent] = Part(agentID: agent) }
            default:
                break
            }
        }
        for item in spend {
            parts[item.agentID, default: Part(agentID: item.agentID)].tokens += item.tokens - (includeCache ? 0 : item.cachedTokens)
            parts[item.agentID]?.cached += item.cachedTokens
        }
        if let assignee, parts[assignee] == nil { parts[assignee] = Part(agentID: assignee) }
        return parts.values.sorted { a, b in
            if (a.agentID == assignee) != (b.agentID == assignee) { return a.agentID == assignee }
            return (a.last ?? .distantPast, b.agentID) > (b.last ?? .distantPast, a.agentID)
        }
    }

    var body: some View {
        let entries = workspace.entries[task.id] ?? []
        let key = Refresh(id: task.id, version: workspace.spendVersion, entries: entries.count)
        let data = try? snapshot?.get()
        let spend = data?.spend ?? []
        let parts = Self.parts(entries: entries, spend: spend, assignee: task.assignee, includeCache: includeCache)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if task.parentID == nil {
                    TaskExecutionControls(id: task.id, workspace: workspace,
                                          used: data?.records.reduce(0) { $0 + $1.inputTokens + $1.outputTokens } ?? 0)
                        .id(task.id)
                }
                TaskReviews(workspace: workspace, task: task)
                Text("Who took part").font(.subheadline.weight(.semibold))
                if parts.isEmpty {
                    Text("No agent has worked on it yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(parts) { part in
                    row(part, hasIt: part.agentID == task.assignee)
                }
                Divider()
                if let data, !data.records.isEmpty {
                    let tokens = TokenBreakdown(data.records).total(includingCache: includeCache)
                    LabeledContent(data.tasks.count == 1 ? "Spend on this task" : "Spend on this task and its subtasks") {
                        Text(verbatim: tokens.formatted()).monospacedDigit()
                    }.font(.subheadline.weight(.semibold))
                    Text(includeCache ? "Tokens including cache reads" : "Tokens excluding cache reads")
                        .font(.caption).foregroundStyle(.secondary)
                } else if case .failure(let error) = snapshot {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                }
                DisclosureGroup("Usage and limits") {
                    if task.parentID == nil {
                        DisclosureGroup("Goal budget including subtasks") {
                            TaskBudget(task: task, metric: .total, used: (data?.records ?? []).reduce(0) {
                                $0 + $1.inputTokens + $1.outputTokens
                            }, goal: true)
                            Text("Includes cache reads. Checked as usage arrives. Zero means unlimited.").font(.caption).foregroundStyle(.secondary)
                        }.id(task.id)
                    }
                    DisclosureGroup("Task token budget") {
                        ForEach(TaskTokenMetric.allCases, id: \.self) { metric in
                            TaskBudget(task: task, metric: metric, used: metric.used(spend))
                        }
                        Text("This task only. Checked as usage arrives. Zero means unlimited.").font(.caption).foregroundStyle(.secondary)
                        let records = (data?.records ?? []).filter { $0.taskID == task.id }
                        if let peak = records.max(by: { $0.inputTokens < $1.inputTokens }) {
                            LabeledContent("Usage records", value: records.count.formatted())
                            Text("Largest input record").font(.headline)
                            Text(verbatim: "@\(peak.agentID) · \(peak.model) · \(peak.at.formatted())")
                            LabeledContent("Uncached input", value: (peak.inputTokens - peak.cachedTokens).formatted())
                            LabeledContent("Cache reads", value: peak.cachedTokens.formatted())
                            LabeledContent("Generated tokens", value: peak.outputTokens.formatted())
                            Text("A record may combine multiple requests.").font(.caption).foregroundStyle(.secondary)
                        }
                    }.id(task.id)
                    if let data, !data.records.isEmpty {
                        TokenReport(tasks: data.tasks, records: data.records, answers: data.answers, sheet: false)
                            .padding(.horizontal, -12)
                    }
                }.id(task.id)
                Divider()
                TaskActivitySummary(task: task, workspace: workspace, entries: entries).id(task.id)
                Button("Rate answers", systemImage: "checkmark.bubble") { ratesAnswers = true }
                    .buttonStyle(.link)
                    .sheet(isPresented: $ratesAnswers) { AnswerFeedbackSheet(task: task, workspace: workspace) }
                TaskReplay(entries: entries).id(task.id)
                TaskConnections(workspace: workspace, task: task).id(task.id)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
        .accessibilityLabel("Task")
        .task(id: key) {
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let store = workspace.store
            let usage = workspace.usage
            let current = task
            let result = await Task.detached(priority: .utility) {
                Result {
                    let tasks = [current] + (try store?.allSubtasks(of: current.id) ?? [])
                    let ids = tasks.map(\.id)
                    return Snapshot(spend: try usage?.spend(ofTask: current.id) ?? [], tasks: tasks,
                                    records: try usage?.records(ofTasks: ids) ?? [],
                                    answers: try store?.answerCount(in: ids) ?? 0)
                }
            }.value
            guard !Task.isCancelled else { return }
            snapshot = result
        }
    }

    private func row(_ part: Part, hasIt: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            AgentAvatar(agentID: part.agentID, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: "@" + part.agentID)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AgentLook.color(part.agentID))
                    if hasIt {
                        Text("Has the task")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AgentLook.color(part.agentID).opacity(0.15), in: Capsule())
                    }
                }
                // Its answers in the conversation — not the model calls under them, which the spend below counts — and
                // its tokens without the cache's, which only cost a tenth (an audit, 2026-12-16: "Turns 12" beside
                // "79 model turns", and 5.1M of which 4.9M from the cache, read as the same kind of number).
                Group {
                    if part.turns > 0 {
                        Text("Answers: \(part.turns)")
                    } else if part.tokens > 0 {
                        Text("As a helper")
                    } else {
                        Text("No answer yet")
                    }
                    if !includeCache, part.cached > 0 {
                        Text("\(shortTokens(part.tokens)) tokens, +\(shortTokens(part.cached)) from the cache")
                    } else if part.tokens > 0 {
                        Text("\(shortTokens(part.tokens)) tokens")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                if let last = part.last {
                    Text(last, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct TaskExecutionControls: View {
    let id: UUID
    let workspace: TaskWorkspace
    let used: Int
    @AppStorage private var solo: Bool
    @AppStorage private var limit: Int

    init(id: UUID, workspace: TaskWorkspace, used: Int) {
        self.id = id
        self.workspace = workspace
        self.used = used
        _solo = AppStorage(wrappedValue: false, TaskExecution.soloKey(id))
        _limit = AppStorage(wrappedValue: 0, TaskTokenMetric.goalKey(id))
    }

    var body: some View {
        Toggle("Single agent", isOn: Binding(get: { solo }, set: {
            workspace.setSolo($0, goal: id, keeping: id)
        }))
        Text("Turning this on stops other task agents and disables automatic delegation.")
            .font(.caption).foregroundStyle(.secondary)
        if limit > 0 {
            ProgressView(value: Double(min(used, limit)), total: Double(limit)) {
                Text("Goal budget including subtasks")
            }
            Text(verbatim: used.formatted() + " / " + limit.formatted()).monospacedDigit()
            Text("Includes cache reads. Checked as usage arrives. Zero means unlimited.").font(.caption).foregroundStyle(.secondary)
            if TaskExecution.blocksDelegation(used: used, limit: limit) {
                Text(used >= limit ? "Goal token limit reached" : "Delegation paused at 90% of the goal budget")
                    .foregroundStyle(.orange)
            } else if Double(used) >= Double(limit) * 0.7 {
                Text("Over 70% of the goal budget used").foregroundStyle(.orange)
            }
        }
    }
}

private struct TaskBudget: View {
    let used: Int
    let metric: TaskTokenMetric
    @AppStorage private var limit: Int
    init(task: ProjectTask, metric: TaskTokenMetric, used: Int, goal: Bool = false) {
        self.used = used
        self.metric = metric
        _limit = AppStorage(wrappedValue: 0, goal ? TaskTokenMetric.goalKey(task.id) : metric.key(task.id))
    }
    private var title: LocalizedStringKey {
        switch metric {
        case .total: "Total tokens"
        case .uncached: "Uncached input"
        case .cached: "Cache reads"
        case .output: "Generated tokens"
        }
    }
    var body: some View {
        VStack(alignment: .leading) {
            LabeledContent { Text(used.formatted()).monospacedDigit() } label: { Text(title) }
            TextField("Token limit", value: Binding(get: { limit }, set: { limit = max(0, $0) }), format: .number)
                .accessibilityLabel(Text(title))
            if limit > 0 {
                ProgressView(value: Double(min(limit, used)), total: Double(limit))
                    .tint(used >= limit ? .red : .accentColor)
            }
        }
    }
}

private struct TaskReplay: View {
    let entries: [TaskEntry]
    @State private var expanded = false
    @State private var index = 0

    var body: some View {
        DisclosureGroup("Turn replay", isExpanded: $expanded) {
            if expanded {
                let turns = entries.filter { if case .turn = $0.kind { true } else { false } }
                if turns.isEmpty { Text("No agent has worked on it yet.").foregroundStyle(.secondary) }
                else {
                    let position = min(index, turns.count - 1)
                    let entry = turns[position]
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button { index = position - 1 } label: { Image(systemName: "chevron.left") }
                                .disabled(position == 0).help("Previous turn")
                            Spacer()
                            Text(verbatim: "\(position + 1) / \(turns.count)").monospacedDigit()
                            Spacer()
                            Button { index = position + 1 } label: { Image(systemName: "chevron.right") }
                                .disabled(position + 1 == turns.count).help("Next turn")
                        }
                        if turns.count > 1 {
                            Slider(value: Binding(get: { Double(position) }, set: { index = Int($0) }),
                                   in: 0...Double(turns.count - 1), step: 1)
                        }
                        if case let .turn(agent, prompt, answer, steps, error, _) = entry.kind {
                            Text(verbatim: "@" + agent).bold()
                            Text(entry.at, format: .dateTime.day().month().hour().minute().second()).foregroundStyle(.secondary)
                            Text(verbatim: prompt).textSelection(.enabled)
                            ForEach(steps.indices, id: \.self) { number in
                                Text(verbatim: steps[number]).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            if let error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                            Text(verbatim: answer).textSelection(.enabled)
                        }
                    }.font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
