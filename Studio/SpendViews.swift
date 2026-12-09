import Charts
import Store
import StudioArt
import SwiftUI

/// Tokens in short: 12.3K.
func shortTokens(_ count: Int) -> String {
    count.formatted(.number.notation(.compactName))
}

func money(_ amount: Double) -> String {
    amount.formatted(.currency(code: "USD").precision(.fractionLength(amount < 1 ? 3 : 2)))
}

/// What a task cost so far, by its header: tokens, and money where the agents have prices; a click shows its
/// statistics by model and over time.
struct TaskSpendChip: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    @State private var showsDetail = false

    var body: some View {
        let spend = workspace.spend(of: task.id)
        if !spend.isEmpty {
            let tokens = spend.reduce(0) { $0 + $1.tokens }
            let costs = spend.compactMap(workspace.cost)
            Button {
                showsDetail.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    Text(verbatim: shortTokens(tokens))
                    if !costs.isEmpty { Text(verbatim: "· " + money(costs.reduce(0, +))) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("The task’s tokens by model and over time")
            .popover(isPresented: $showsDetail, arrowEdge: .bottom) {
                TaskSpendDetail(workspace: workspace, task: task)
            }
        }
    }
}

/// A task's spend: the total, each model's tokens read and written, how they grew turn by turn, and who spent
/// them.
struct TaskSpendDetail: View {
    let workspace: TaskWorkspace
    let task: ProjectTask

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

    var body: some View {
        let spend = workspace.spend(of: task.id)
        let records = workspace.usage(of: task.id)
        let costs = spend.compactMap(workspace.cost)
        let models = Dictionary(grouping: spend, by: \.model).map { model, items in
            (model: model, input: items.reduce(0) { $0 + $1.inputTokens }, output: items.reduce(0) { $0 + $1.outputTokens })
        }.sorted { $0.input + $0.output > $1.input + $1.output }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Spend on this task").font(.headline)
                Spacer()
                Text(verbatim: shortTokens(spend.reduce(0) { $0 + $1.tokens }) + (costs.isEmpty ? "" : " · " + money(costs.reduce(0, +))))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text("\(records.count) model turns")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("By model").font(.subheadline.weight(.semibold))
            Chart(models.flatMap { [Part(model: $0.model, kind: String(localized: "Read"), tokens: $0.input),
                                    Part(model: $0.model, kind: String(localized: "Written"), tokens: $0.output)] }) { part in
                BarMark(x: .value("Tokens", part.tokens), y: .value("Model", part.model))
                    .foregroundStyle(by: .value("Kind", part.kind))
            }
            .chartXAxis { AxisMarks { value in
                AxisGridLine()
                AxisValueLabel { if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) } }
            } }
            .frame(height: CGFloat(max(models.count, 1)) * 28 + 40)

            if records.count > 1 {
                Text("Over time").font(.subheadline.weight(.semibold))
                Chart(points(records)) { point in
                    LineMark(x: .value("Time", point.at), y: .value("Tokens", point.tokens))
                        .foregroundStyle(by: .value("Model", point.model))
                        .interpolationMethod(.stepEnd)
                }
                .chartYAxis { AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel { if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) } }
                } }
                .frame(height: 140)
            }

            Divider()
            ForEach(spend) { item in
                HStack(spacing: 8) {
                    AgentAvatar(agentID: item.agentID, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "@" + item.agentID).font(.callout.weight(.medium))
                        Text(verbatim: item.model).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(shortTokens(item.inputTokens)) read · \(shortTokens(item.outputTokens)) written")
                            .font(.caption.monospacedDigit())
                        if let cost = workspace.cost(item) {
                            Text(verbatim: money(cost)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if costs.isEmpty {
                Text("Money shows where the team’s agents have prices: Edit Project → Team.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 420)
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

/// The project's spend this month on its panel: each agent's tokens and, where priced, money.
struct ProjectSpendCard: View {
    let workspace: TaskWorkspace

    var body: some View {
        let spend = workspace.monthSpend()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Spend this month").font(.headline)
                Spacer()
                let costs = spend.compactMap(workspace.cost)
                if !costs.isEmpty {
                    Text(verbatim: money(costs.reduce(0, +))).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if spend.isEmpty {
                Text("Nothing yet. Agents’ tokens show up here as they work.")
                    .foregroundStyle(.secondary)
            }
            ForEach(spend) { item in
                HStack(spacing: 8) {
                    AgentAvatar(agentID: item.agentID, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "@" + item.agentID).font(.callout.weight(.medium))
                        Text(verbatim: item.model).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(verbatim: shortTokens(item.tokens)).font(.callout.monospacedDigit())
                        if let cost = workspace.cost(item) {
                            Text(verbatim: money(cost)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}
