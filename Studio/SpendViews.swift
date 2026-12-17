import Charts
import Store
import StudioArt
import SwiftUI

/// Tokens in short: 12.3K.
func shortTokens(_ count: Int) -> String {
    count.formatted(.number.notation(.compactName))
}

/// What a task took so far, by its header: tokens; a click shows them by model and over time.
struct TaskSpendChip: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @State private var showsDetail = false

    var body: some View {
        // A goal's with its subtasks' (the user, 2026-12-16).
        let spend = workspace.totalSpend(of: task.id)
        if !spend.isEmpty {
            // Without the tokens read back from the cache, which cost a tenth: the number that reads as the cost.
            let tokens = spend.reduce(0) { $0 + $1.tokens - $1.cachedTokens }
            Button {
                showsDetail.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    Text(verbatim: shortTokens(tokens))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(workspace.subtaskTree(of: task.id).isEmpty
                  ? "The task’s tokens, without those read from the cache; by model and over time"
                  : "The task’s tokens with its subtasks’, without those read from the cache; by task, by model and over time")
            .popover(isPresented: $showsDetail, arrowEdge: .bottom) {
                TaskSpendDetail(workspace: workspace, task: task)
            }
            #if DEBUG
            // `-StudioSheet taskSpend` opens it, for screenshots.
            .task { if DebugSheet.wants("taskSpend") { try? await Task.sleep(for: .seconds(1)); showsDetail = true } }
            #endif
        }
    }
}

/// A task's spend: the total, each model's tokens read and written, how they grew turn by turn, and who spent
/// them.
struct TaskSpendDetail: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    /// The popover's width; nil in the task's panel, which it fills.
    var width: CGFloat? = 420

    /// A model's tokens of one kind, for the bars.
    private struct Part: Identifiable {
        let model: String
        let kind: String
        let tokens: Int
        var id: String { model + kind }
    }

    /// The task's tokens on a model up to a moment.
    private struct Point: Identifiable {
        let model: String
        let at: Date
        let tokens: Int
        let index: Int
        var id: Int { index }
    }

    /// Round marks from 0 past `most`: three or four of them, a step of 1, 2, 2.5 or 5 times a power of ten.
    static func marks(upTo most: Int) -> [Int] {
        let most = Double(max(most, 1))
        let magnitude = pow(10, floor(log10(most / 3)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { most / $0 <= 4 } ?? magnitude * 10
        let top = ceil(most / step) * step
        return stride(from: 0, through: top + step / 2, by: step).map { Int($0) }
    }

    /// Where an axis label sits on its mark: the first starts there, the last ends there, the rest are centred —
    /// so none runs out of the chart.
    static func labelAnchor(_ index: Int, of count: Int) -> UnitPoint {
        if count > 1, index == count - 1 { return .topTrailing }
        if count > 1, index == 0 { return .topLeading }
        return .top
    }

    private func spendRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }

    var body: some View {
        let spend = workspace.totalSpend(of: task.id)
        let records = workspace.usage(of: task.id, withSubtasks: true)
        let breakdown = workspace.spendBreakdown(of: task.id)
        let models = Dictionary(grouping: spend, by: \.model).map { model, items in
            (model: model, input: items.reduce(0) { $0 + $1.inputTokens }, output: items.reduce(0) { $0 + $1.outputTokens },
             cached: items.reduce(0) { $0 + $1.cachedTokens }, written: items.reduce(0) { $0 + $1.cacheWriteTokens })
        }.sorted { $0.input + $0.output > $1.input + $1.output }
        VStack(alignment: .leading, spacing: 14) {
            Text(breakdown == nil ? "Spend on this task" : "Spend on this task and its subtasks").font(.headline)
            // Each number named for what it counts, none of them a total that reads as the price: the cache's tokens,
            // most of them, cost a tenth (an audit, 2026-12-16).
            let cached = spend.reduce(0) { $0 + $1.cachedTokens }
            let written = spend.reduce(0) { $0 + $1.cacheWriteTokens }
            let input = spend.reduce(0) { $0 + $1.inputTokens }
            let output = spend.reduce(0) { $0 + $1.outputTokens }
            let answers = ([task] + (breakdown?.dropFirst().map(\.task) ?? [])).reduce(0) { count, item in
                count + (workspace.entries[item.id] ?? (try? workspace.store?.entries(of: item.id)) ?? []).filter { if case .turn = $0.kind { true } else { false } }.count
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                if answers > 0 { spendRow("Agents' answers", "\(answers)") }
                spendRow("Model calls", "\(records.count)")
                spendRow("Read anew", shortTokens(max(input - cached - written, 0)))
                if written > 0 { spendRow("Written to the cache", shortTokens(written)) }
                if cached > 0 { spendRow("From the cache", shortTokens(cached)) }
                spendRow("Generated", shortTokens(output))
            }
            .font(.callout)
            if cached > 0 {
                Text("An agent reads its conversation again at every call; the cache serves it at about a tenth of the price.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if written > 0 {
                // Writes cost a quarter more than reading anew: many of them mean the start of the conversation keeps
                // changing and the cache is paid for again and again.
                Text("\(shortTokens(written)) written to the cache, at a quarter above the full price: \(cacheShare(cached: cached, written: written))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let breakdown { byTask(breakdown) }

            Text("By model").font(.subheadline.weight(.semibold))
            // A row per model, its name over its bar: the chart's own labels sat on the bars in the narrow panel (the
            // user, 2026-12-14). One scale and one order of colours for every row; the axis and the legend under the last.
            let kinds = [String(localized: "Read"), String(localized: "Into the cache"), String(localized: "From the cache"), String(localized: "Written")]
            let most = max(models.map { $0.input + $0.output }.max() ?? 0, 1)
            // Round marks, the last of them the chart's right edge: its label ends there, inside the panel.
            let marks = Self.marks(upTo: most)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(models.enumerated()), id: \.element.model) { index, model in
                    let last = index == models.count - 1
                    Text(verbatim: model.model).font(.code(-2)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Chart([Part(model: model.model, kind: kinds[0], tokens: max(model.input - model.cached - model.written, 0)),
                           Part(model: model.model, kind: kinds[1], tokens: model.written),
                           Part(model: model.model, kind: kinds[2], tokens: model.cached),
                           Part(model: model.model, kind: kinds[3], tokens: model.output)]) { part in
                        BarMark(x: .value("Tokens", part.tokens), y: .value("Model", part.model), height: .fixed(12))
                            .foregroundStyle(by: .value("Kind", part.kind))
                    }
                    .chartForegroundStyleScale(domain: kinds)
                    .chartXScale(domain: 0...(marks.last ?? most))
                    .chartYAxis(.hidden)
                    .chartXAxis {
                        if last {
                            AxisMarks(values: marks) { value in
                                AxisGridLine()
                                // The outer ones inside the chart: centred, the last ran off the panel's edge.
                                AxisValueLabel(anchor: Self.labelAnchor(value.index, of: value.count)) {
                                    if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) }
                                }
                            }
                        } else {
                            AxisMarks(values: marks) { _ in AxisGridLine() }
                        }
                    }
                    .chartLegend(last ? .visible : .hidden)
                    .frame(height: last ? 60 : 14)
                }
            }

            if records.count > 1, let start = records.first?.at, let end = records.last?.at, end > start {
                Text("Over time").font(.subheadline.weight(.semibold))
                // Four times from the first call to the last, the outer ones at the chart's edges.
                let times = (0...3).map { start.addingTimeInterval(end.timeIntervalSince(start) * Double($0) / 3) }
                let format: Date.FormatStyle = end.timeIntervalSince(start) < 240 ? .dateTime.hour().minute().second() : .dateTime.hour().minute()
                Chart(points(records)) { point in
                    LineMark(x: .value("Time", point.at), y: .value("Tokens", point.tokens))
                        .foregroundStyle(by: .value("Model", point.model))
                        .interpolationMethod(.stepEnd)
                }
                // The tokens on the left, so the line ends at the chart's right edge, clear of them; the time in
                // several steps, the outer ones inside the chart (the user, 2026-12-17: one time under the chart, the
                // line running into the numbers).
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine()
                    AxisValueLabel { if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) } }
                } }
                .chartXScale(domain: start...end)
                .chartXAxis { AxisMarks(values: times) { value in
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel(format: format, anchor: Self.labelAnchor(value.index, of: value.count))
                } }
                .frame(height: 140)
            }

            Divider()
            ForEach(spend) { item in
                HStack(spacing: 8) {
                    AgentAvatar(agentID: item.agentID, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "@" + item.agentID).font(.callout.weight(.medium))
                        Text(verbatim: item.model).font(.code(-2)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    GuessedMark(guessed: item.estimatedTokens)
                    Group {
                        if item.cacheWriteTokens > 0 {
                            Text("\(shortTokens(max(item.inputTokens - item.cachedTokens - item.cacheWriteTokens, 0))) read + \(shortTokens(item.cacheWriteTokens)) into the cache + \(shortTokens(item.cachedTokens)) from it · \(shortTokens(item.outputTokens)) written")
                        } else if item.cachedTokens > 0 {
                            Text("\(shortTokens(item.inputTokens - item.cachedTokens)) read + \(shortTokens(item.cachedTokens)) cached · \(shortTokens(item.outputTokens)) written")
                        } else {
                            Text("\(shortTokens(item.inputTokens)) read · \(shortTokens(item.outputTokens)) written")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(16)
        .frame(width: width)
    }

    /// The goal's own tokens and each subtask's, without the cache's, each with a bar on one scale.
    @ViewBuilder private func byTask(_ breakdown: [(task: ProjectTask, spend: TaskSpend?)]) -> some View {
        let tokens = breakdown.map { item in item.spend.map { $0.tokens - $0.cachedTokens } ?? 0 }
        let most = max(tokens.max() ?? 0, 1)
        Text("By task").font(.subheadline.weight(.semibold))
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(breakdown.enumerated()), id: \.element.task.id) { index, item in
                let isGoal = index == 0
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if isGoal {
                            Image(systemName: "flag.fill").font(.caption2).foregroundStyle(.secondary)
                            Text("This task").font(.callout.weight(.medium))
                        } else {
                            StatusDot(status: item.task.status)
                            Text(verbatim: item.task.title).font(.callout).lineLimit(1).truncationMode(.tail)
                                .help(Text(verbatim: item.task.title))
                            if let assignee = item.task.assignee {
                                Text(verbatim: "@" + assignee).font(.caption).foregroundStyle(AgentLook.color(assignee))
                            }
                        }
                        Spacer(minLength: 8)
                        Text(verbatim: tokens[index] > 0 ? shortTokens(tokens[index]) : "—")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(tokens[index] > 0 ? .primary : .secondary)
                            .help(item.spend.map { Text("\(shortTokens($0.cachedTokens)) more read from the cache") } ?? Text(""))
                    }
                    GeometryReader { geometry in
                        Capsule().fill(StudioColor.track)
                            .overlay(alignment: .leading) {
                                Capsule().fill(isGoal ? StudioColor.accent : StudioColor.accent.opacity(0.6))
                                    .frame(width: tokens[index] > 0 ? max(4, geometry.size.width * CGFloat(tokens[index]) / CGFloat(most)) : 0)
                            }
                    }
                    .frame(height: 4)
                    .padding(.leading, isGoal ? 0 : 14)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Each model's running total after each of its turns, from nothing at the task's first turn.
    private func points(_ records: [UsageRecord]) -> [Point] {
        guard let first = records.first?.at else { return [] }
        var totals: [String: Int] = [:]
        var points: [Point] = []
        for record in records {
            if totals[record.model] == nil { points.append(Point(model: record.model, at: first, tokens: 0, index: points.count)) }
            totals[record.model, default: 0] += record.inputTokens + record.outputTokens
            points.append(Point(model: record.model, at: record.at, tokens: totals[record.model]!, index: points.count))
        }
        return points
    }
}

/// The project's spend this month on its panel, by task — the largest first, each opening its task — and by agent
/// when more than one agent or model spent. Tokens read from the prompt cache, about a tenth of the price, are
/// told apart: they are most of an agent's input.
struct ProjectSpendCard: View {
    let workspace: TaskWorkspace
    @State private var showsAll = false
    static let fewTasks = 6

    var body: some View {
        let agents = workspace.monthSpend()
        let tasks = workspace.monthSpendByTask()
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Spend this month").font(.headline)
                Spacer()
                if !tasks.isEmpty {
                    let total = tasks.reduce(0) { $0 + $1.tokens }
                    let cached = tasks.reduce(0) { $0 + $1.cachedTokens }
                    let written = tasks.reduce(0) { $0 + $1.cacheWriteTokens }
                    Text(verbatim: shortTokens(total)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .help(Text("\(shortTokens(cached)) of them read from the cache, \(shortTokens(written)) written to it"))
                }
            }
            if tasks.isEmpty {
                Text("Nothing yet. Agents’ tokens show up here as they work.")
                    .foregroundStyle(.secondary)
            }
            let shown = showsAll ? tasks : Array(tasks.prefix(Self.fewTasks))
            ForEach(shown) { item in
                taskRow(item)
            }
            if tasks.count > Self.fewTasks {
                Button { withAnimation(.snappy) { showsAll.toggle() } } label: {
                    showsAll ? Text("Fewer") : Text("All \(tasks.count)")
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            if agents.count > 1 {
                Text("By agent").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                ForEach(agents) { item in
                    HStack(spacing: 8) {
                        AgentAvatar(agentID: item.agentID, size: 16)
                        Text(verbatim: "@" + item.agentID).font(.callout)
                        Text(verbatim: item.model).font(.code(-2)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        GuessedMark(guessed: item.estimatedTokens)
                        Text(verbatim: shortTokens(item.tokens)).font(.callout.monospacedDigit())
                    }
                }
            }
        }
    }

    private func taskRow(_ item: TaskSpend) -> some View {
        let task = item.taskID.flatMap { workspace.task($0) }
        return Button {
            if let id = task?.id { NotificationCenter.default.post(name: ProjectView.showTaskNotification, object: id) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Group {
                        if let task { Text(verbatim: task.title) }
                        else if item.taskID == nil { Text("Chats and work outside tasks") }
                        else { Text("A deleted task") }
                    }
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Text("\(shortTokens(item.inputTokens - item.cachedTokens)) new · \(shortTokens(item.cachedTokens)) cached · \(shortTokens(item.outputTokens)) out")
                        .help(Text("\(shortTokens(item.cacheWriteTokens)) of the new ones written to the prompt cache"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                GuessedMark(guessed: item.estimatedTokens)
                Text(verbatim: shortTokens(item.tokens)).font(.callout.monospacedDigit())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(task == nil)
        .help(task == nil ? Text("") : Text("Open the task"))
    }
}

/// How much of the reading the cache served, and what it says: little written against much read is a stable prompt.
func cacheShare(cached: Int, written: Int) -> String {
    let both = cached + written
    guard both > 0 else { return "" }
    let share = Int((Double(cached) / Double(both) * 100).rounded())
    return String(localized: "the cache served \(share)% of what went through it.")
}

/// ≈ before a sum with guessed tokens in it: an ACP agent's that told no count of its own.
struct GuessedMark: View {
    let guessed: Int

    var body: some View {
        if guessed > 0 {
            Text(verbatim: "≈")
                .font(.callout)
                .foregroundStyle(.secondary)
                .help(Text("\(shortTokens(guessed)) of these are guessed from what the agent said and its tools returned: it told no count of its own."))
        }
    }
}
