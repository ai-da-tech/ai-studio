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
    @State private var overviewOpen = false
    @State private var journalOpen = false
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
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if task.parentID == nil {
                        Button("Goal overview", systemImage: "list.bullet.rectangle") { overviewOpen = true }
                            .help("Goal overview")
                            .sheet(isPresented: $overviewOpen) { GoalOverviewSheet(workspace: workspace, goal: task).id(task.id) }
                    }
                    Button("Open code with task and terminal", systemImage: "rectangle.split.3x1") {
                        NotificationCenter.default.post(name: ProjectView.openTaskWorkspace, object: task.id)
                    }.help("Open code with task and terminal")
                    Button("Task journal", systemImage: "clock.arrow.circlepath") { journalOpen = true }
                        .help("Task journal")
                        .sheet(isPresented: $journalOpen) { TaskJournalView(workspace: workspace, task: task) }
                    Button("Rate answers", systemImage: "checkmark.bubble") { ratesAnswers = true }
                        .help("Rate answers")
                        .sheet(isPresented: $ratesAnswers) { AnswerFeedbackSheet(task: task, workspace: workspace) }
                }
                .labelStyle(.iconOnly).controlSize(.small).buttonStyle(.glass)
                if task.parentID == nil {
                    TaskExecutionControls(id: task.id, workspace: workspace).id(task.id)
                }
                ParallelTaskNotice(workspace: workspace, task: task)
                SubtaskProgress(workspace: workspace, root: task.id)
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
                    let counts = TokenBreakdown(data.records)
                    HStack(alignment: .firstTextBaseline) {
                        Text(data.tasks.count == 1 ? "Spend on this task" : "Spend on this task and its subtasks")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        GuessedMark(guessed: counts.guessed(includingCache: includeCache))
                        Text(verbatim: counts.total(includingCache: includeCache).formatted())
                            .monospacedDigit().fixedSize().textSelection(.enabled)
                    }.font(.subheadline.weight(.semibold))
                    Text(includeCache ? "Tokens including cache reads" : "Tokens excluding cache reads")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Token usage") {
                        VStack(alignment: .leading, spacing: 6) {
                            let records = data.records.filter { $0.taskID == task.id }
                            if let peak = records.max(by: { $0.inputTokens < $1.inputTokens }) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Largest input record").fontWeight(.semibold)
                                    Text(verbatim: "@\(peak.agentID) · \(peak.model) · \(peak.at.formatted())")
                                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    if data.tasks.count > 1 { UsageMetric("Usage records", records.count) }
                                    UsageMetric("Uncached input", peak.inputTokens - peak.cachedTokens)
                                    UsageMetric("Cache reads", peak.cachedTokens)
                                    UsageMetric("Generated tokens", peak.outputTokens)
                                    Text("A record may combine multiple requests.").font(.caption).foregroundStyle(.secondary)
                                }.font(.callout)
                                Divider()
                            }
                            TokenReport(tasks: data.tasks, records: data.records, answers: data.answers,
                                        store: workspace.store, sheet: false, embedded: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.id(task.id)
                } else if case .failure(let error) = snapshot {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                }
                Divider()
                TaskActivitySummary(task: task, workspace: workspace, entries: entries).id(task.id)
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
                FlowLayout(spacing: 6) {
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
                    if let last = part.last { Text(last, format: .relative(presentation: .named)) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct TaskExecutionControls: View {
    let id: UUID
    let workspace: TaskWorkspace
    @AppStorage private var solo: Bool

    init(id: UUID, workspace: TaskWorkspace) {
        self.id = id
        self.workspace = workspace
        _solo = AppStorage(wrappedValue: false, TaskExecution.soloKey(id))
    }

    var body: some View {
        Toggle("Single agent", isOn: Binding(get: { solo }, set: {
            workspace.setSolo($0, goal: id, keeping: id)
        }))
        Text("Turning this on stops other task agents and disables automatic delegation.")
            .font(.caption).foregroundStyle(.secondary)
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

private struct SubtaskProgress: View {
    let workspace: TaskWorkspace
    let root: UUID
    @State private var expanded = false

    private var rows: [(task: ProjectTask, depth: Int)] {
        KanbanSettings.rows(workspace.subtasks(of: root), expanded: nil, children: workspace.subtasks)
    }

    var body: some View {
        let items = rows
        if !items.isEmpty {
            let done = items.count { $0.task.status == .done }
            DisclosureGroup(isExpanded: $expanded) {
                if expanded {
                    ForEach(items, id: \.task.id) { row in
                        VStack(alignment: .leading) {
                            Text(verbatim: row.task.title).lineLimit(2)
                            HStack {
                                Text(row.task.status.title)
                                if let agent = row.task.assignee { Text(verbatim: "@" + agent) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.leading, CGFloat(min(row.depth, 6)) * 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } label: {
                ProgressView(value: Double(done), total: Double(items.count)) {
                    Text("Subtask progress")
                } currentValueLabel: { Text(verbatim: "\(done) / \(items.count)") }
            }
        }
    }
}
