import UniformTypeIdentifiers
import AgentKit
import Store
import SwiftUI

struct UsageAnalysisButton: View {
    let source: Source
    @State private var presented = false

    enum Source {
        case projects([TaskWorkspace], Date)
        case tasks([ProjectTask], [UsageRecord], TaskStore?)
    }

    var body: some View {
        Button("Analyze usage", systemImage: "chart.bar.xaxis") { presented = true }
            .sheet(isPresented: $presented) { UsageAnalysis(source: source) }
    }
}

private struct UsageAnalysis: View {
    let source: UsageAnalysisButton.Source
    @Environment(\.dismiss) private var dismiss
    @AppStorage("cost.usdPerMillion") private var stored = Data()
    @State private var ledger: UsageLedger?
    @State private var failure: String?
    @State private var names: [UUID: String] = [:]
    @State private var rates: [String: TokenRates] = [:]
    @State private var query = ""
    @State private var group = Grouping.task
    @State private var order = Ranking.tokens
    @State private var agent = ""
    @State private var model = ""
    @State private var project: UUID?
    @State private var onlyEstimated = false
    @State private var limit = 30

    private enum Grouping { case task, agent, model, day, project }
    private typealias Ranking = UsageRanking

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Token usage").font(.title2.bold())
                if case .projects(_, let start) = source {
                    Text(start, format: .dateTime.day().month().year().hour().minute())
                    Text("– Now")
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            else if let ledger {
                filters(ledger)
                results(ledger)
            } else { ProgressView() }
        }
        .padding(20)
        .frame(minWidth: 700, idealWidth: 840, minHeight: 480, idealHeight: 680)
        .task {
            rates = (try? JSONDecoder().decode([String: TokenRates].self, from: stored)) ?? [:]
            switch source {
            case .projects(let workspaces, let start):
                names = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.project.id, $0.project.name) })
                let ids = Array(names.keys)
                let usage = workspaces.first?.usage
                do {
                    ledger = try await Task.detached { try usage?.ledger(projects: ids, since: start) }.value
                    if ledger == nil { failure = String(localized: "No usage recorded") }
                } catch { failure = error.localizedDescription }
            case .tasks(let tasks, let records, _):
                ledger = UsageLedger(records: records, titles: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.title) }))
            }
        }
    }

    private func filters(_ ledger: UsageLedger) -> some View {
        VStack(spacing: 8) {
            HStack {
                TextField("Search tasks, agents or models", text: $query)
                    .textFieldStyle(.roundedBorder)
                Toggle("Estimated only", isOn: $onlyEstimated).toggleStyle(.checkbox)
                Button("Reset filters") {
                    query = ""; agent = ""; model = ""; project = nil; onlyEstimated = false
                }
            }
            HStack {
                if names.count > 1 {
                    Picker("Project", selection: $project) {
                        Text("All projects").tag(UUID?.none)
                        ForEach(names.keys.sorted { names[$0]! < names[$1]! }, id: \.self) { id in
                            Text(verbatim: names[id] ?? "").tag(Optional(id))
                        }
                    }
                }
                Picker("Agent", selection: $agent) {
                    Text("All agents").tag("")
                    ForEach(Set(ledger.records.map(\.agentID)).sorted(), id: \.self) { name in
                        Text(verbatim: "@" + name).tag(name)
                    }
                }
                Picker("Model", selection: $model) {
                    Text("All models").tag("")
                    ForEach(ledger.records.reduce(into: [String: String]()) {
                        $0[$1.rateKey] = $1.provider + " · " + $1.model
                    }.sorted { $0.value < $1.value }, id: \.key) { item in
                        Text(verbatim: item.value).tag(item.key)
                    }
                }
            }
        }
    }

    private func results(_ ledger: UsageLedger) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = ledger.records.filter { item in
            (agent.isEmpty || item.agentID == agent) && (model.isEmpty || item.rateKey == model)
            && (project == nil || item.projectID == project) && (!onlyEstimated || item.estimated)
            && (term.isEmpty || [taskName(item, ledger), "@" + item.agentID, item.model, item.provider,
                                 item.taskID?.uuidString ?? ""].contains { $0.localizedStandardContains(term) })
        }
        let bill = UsageBill(rows, rates: rates)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if rows.isEmpty { Text("No usage recorded") }
                else {
                    HStack {
                        Spacer()
                        Button("Export CSV") { export(rows, as: .csv) }
                        Button("Export JSON") { export(rows, as: .json) }
                    }
                    breakdown(bill, count: rows.count)
                        .padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                    if case .tasks(let tasks, _, let store) = source, let store {
                        TaskContextAnalysis(ids: tasks.map(\.id), store: store)
                    }
                    rankings(rows, ledger, bill)
                }
            }.padding(.trailing, 8)
        }.textSelection(.enabled)
    }

    private func export(_ rows: [UsageRecord], as format: UsageExport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .csv ? .commaSeparatedText : .json]
        panel.nameFieldStringValue = format == .csv ? "usage.csv" : "usage.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let prices = rates
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try format.data(rows, rates: prices).write(to: url, options: .atomic)
                }.value
            } catch { NSApp.presentError(error) }
        }
    }

    private func money(_ value: Decimal?) -> String {
        value?.formatted(.currency(code: "USD").precision(.fractionLength(2...8))) ?? String(localized: "No rate")
    }

    private func share(_ n: Int, _ total: Int) -> String {
        guard total > 0 else { return "—" }
        return (Double(n) / Double(total)).formatted(.percent.precision(.fractionLength(1)))
    }

    private func breakdown(_ bill: UsageBill, count: Int) -> some View {
        let c = bill.counts
        let total = c.total(includingCache: true)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                LabeledContent("Total including cache reads", value: total.formatted())
                Divider()
                LabeledContent("Subtotal with known rates", value: money(bill.subtotal))
            }.font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                component("Read anew", c.fresh, .blue, total, bill.subtotal == nil ? nil : bill.fresh)
                component("Written to the cache", c.written, .orange, total, bill.subtotal == nil ? nil : bill.written)
                component("From the cache", c.cached, .teal, total, bill.subtotal == nil ? nil : bill.cached)
                component("Generated", c.generated, .purple, total, bill.subtotal == nil ? nil : bill.generated)
            }
            HStack {
                LabeledContent("Usage records", value: count.formatted())
                Divider()
                LabeledContent("Cache share of input", value: share(c.cached, c.fresh + c.cached + c.written))
                Divider()
                LabeledContent("Estimated usage", value: c.estimated.formatted())
            }.font(.caption)
            if bill.missing > 0 {
                LabeledContent("Records excluded from cost (missing rates)", value: bill.missing.formatted())
                    .foregroundStyle(.orange).font(.caption)
            }
            Text("Costs use current rates. Estimates are included. A record may combine multiple requests.")
                .font(.caption).foregroundStyle(.secondary)
        }.monospacedDigit()
    }

    private func component(_ title: LocalizedStringKey, _ n: Int, _ color: Color, _ total: Int, _ cost: Decimal?) -> some View {
        GridRow {
            Text(title)
            ProgressView(value: Double(n), total: Double(max(1, total))).tint(color)
            Text(verbatim: n.formatted()).gridColumnAlignment(.trailing)
            Text(verbatim: share(n, total)).gridColumnAlignment(.trailing).foregroundStyle(.secondary)
            Text(verbatim: money(cost)).gridColumnAlignment(.trailing)
        }
    }

    private func taskName(_ item: UsageRecord, _ ledger: UsageLedger) -> String {
        guard let id = item.taskID else { return String(localized: "Chats and work outside tasks") }
        return ledger.titles[id] ?? String(localized: "A deleted task") + " · " + id.uuidString.prefix(8)
    }

    private func key(_ row: UsageRecord) -> String {
        switch group {
        case .agent: row.agentID
        case .model: row.rateKey
        case .project: row.projectID?.uuidString ?? ""
        case .task: row.taskID?.uuidString ?? row.projectID?.uuidString ?? ""
        case .day: Calendar.current.startOfDay(for: row.at).formatted(date: .numeric, time: .omitted)
        }
    }

    private func title(_ item: UsageRecord, _ ledger: UsageLedger) -> String {
        let projectName = item.projectID.flatMap { names[$0] } ?? ""
        switch group {
        case .agent: return "@" + item.agentID
        case .model: return item.provider + " · " + item.model
        case .project: return projectName
        case .task: return (names.count > 1 ? projectName + " · " : "") + taskName(item, ledger)
        case .day: return key(item)
        }
    }

    private struct Bucket: Identifiable {
        let id: String
        let rows: [UsageRecord]
        let bill: UsageBill
    }

    private func rankings(_ rows: [UsageRecord], _ ledger: UsageLedger, _ total: UsageBill) -> some View {
        let buckets = Dictionary(grouping: rows, by: key).map {
            Bucket(id: $0.key, rows: $0.value, bill: UsageBill($0.value, rates: rates))
        }.sorted {
            let a = order.value($0.bill), b = order.value($1.bill)
            return a == b ? $0.id < $1.id : a > b
        }
        return Group {
            HStack {
                Picker("Group by", selection: $group) {
                    Text("Task").tag(Grouping.task)
                    Text("Agent").tag(Grouping.agent)
                    Text("Model").tag(Grouping.model)
                    Text("Day").tag(Grouping.day)
                    if names.count > 1 { Text("Project").tag(Grouping.project) }
                }
                Picker("Largest first", selection: $order) {
                    Text("Total tokens").tag(Ranking.tokens)
                    Text("Subtotal with known rates").tag(Ranking.cost)
                    Text("Read anew").tag(Ranking.fresh)
                    Text("Generated").tag(Ranking.generated)
                    Text("From the cache").tag(Ranking.cached)
                }
            }
            ForEach(buckets.prefix(limit)) { bucket in
                if let first = bucket.rows.first {
                    DisclosureGroup {
                        breakdown(bucket.bill, count: bucket.rows.count)
                        UsageRecordList(rows: bucket.rows, titles: ledger.titles, rates: rates)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: title(first, ledger)).lineLimit(2)
                                Spacer()
                                let amount = order.value(bucket.bill)
                                let sum = order.value(total)
                                if sum > 0 && (order != .cost || bucket.bill.subtotal != nil) {
                                    Text(verbatim: (amount / sum).formatted(.percent.precision(.fractionLength(1))))
                                        .foregroundStyle(.secondary)
                                }
                                if order != .cost { Text(verbatim: amount.formatted()).bold() }
                                Text(verbatim: money(bucket.bill.subtotal)).foregroundStyle(.secondary)
                            }.monospacedDigit()
                            ProgressView(value: NSDecimalNumber(decimal: order.value(bucket.bill)).doubleValue,
                                         total: max(0.000000001, NSDecimalNumber(decimal: order.value(total)).doubleValue))
                        }
                    }
                    Divider()
                }
            }
            if buckets.count > limit { Button("Show more") { limit += 30 } }
        }
    }
}

private struct UsageRecordList: View {
    let rows: [UsageRecord]
    let titles: [UUID: String]
    let rates: [String: TokenRates]
    @State private var limit = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows.prefix(limit)) { item in
                let bill = UsageBill([item], rates: rates)
                let c = bill.counts
                Divider()
                HStack {
                    Text(item.at, format: .dateTime.day().month().year().hour().minute().second())
                    Text(verbatim: "@"+item.agentID+" · "+item.provider+" · "+item.model)
                    Spacer()
                    if item.estimated { Text("Estimated usage").foregroundStyle(.orange) }
                    if let price = bill.subtotal {
                        Text(verbatim: price.formatted(.currency(code: "USD").precision(.fractionLength(2...8))))
                    } else { Text("No rate") }
                }
                if let id = item.taskID, let title = titles[id] { Text(verbatim: title).foregroundStyle(.secondary) }
                FlowLayout(spacing: 10) {
                    LabeledContent("Read anew", value: c.fresh.formatted())
                    LabeledContent("Written to the cache", value: c.written.formatted())
                    LabeledContent("From the cache", value: c.cached.formatted())
                    LabeledContent("Generated", value: c.generated.formatted())
                }.foregroundStyle(.secondary)
            }
            if rows.count > limit { Button("Show more") { limit += 20 } }
        }.font(.caption.monospacedDigit()).padding(.vertical, 8)
    }
}

private struct TaskContextAnalysis: View {
    let ids: [UUID]
    let store: TaskStore
    @State private var expanded = false
    @State private var snapshot: Snapshot?
    @State private var failure: String?

    private struct Snapshot: Sendable {
        var input = RequestEstimate()
        var turns = 0
        var covered = 0
    }

    var body: some View {
        DisclosureGroup("What filled the context?", isExpanded: $expanded) {
            if let snapshot {
                VStack(alignment: .leading, spacing: 8) {
                    Text("All saved turns in this task and its subtasks, regardless of filters. Repeated input counts each time it was sent.")
                        .foregroundStyle(.secondary)
                    LabeledContent("Turns with input details", value: "\(snapshot.covered) / \(snapshot.turns)")
                    if snapshot.covered > 0 { InputComposition(input: snapshot.input) }
                    else { Text("No input details were saved for these turns.") }
                }.font(.callout).padding(.vertical, 8)
            } else if let failure { Text(verbatim: failure).foregroundStyle(.red) }
            else if expanded {
                ProgressView().task {
                    do {
                        snapshot = try await Task.detached(priority: .utility) { [ids, store] in
                            var report = Snapshot()
                            for id in ids {
                                for entry in try store.entries(of: id) {
                                    guard case .turn(_, _, _, _, _, let cost) = entry.kind else { continue }
                                    report.turns += 1
                                    if let data = cost?.inputEstimate,
                                       let input = try? JSONDecoder().decode(RequestEstimate.self, from: data), input.total > 0 {
                                        report.covered += 1
                                        report.input.add(input)
                                    }
                                }
                            }
                            return report
                        }.value
                    } catch { failure = error.localizedDescription }
                }
            }
        }
    }
}

struct InputComposition: View {
    let input: RequestEstimate

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Estimated input tokens", value: input.total.formatted()).font(.headline)
            Text("Approximate context size. These figures are separate from billing.").font(.caption).foregroundStyle(.secondary)
            category("Instructions", input.system)
            category("Tool definitions", input.tools)
            category("History", input.history)
            category("Tool results", input.results)
            if !input.byTool.isEmpty {
                DisclosureGroup("Tool results by name") {
                    ForEach(input.topTools(input.byTool.count), id: \.name) { tool in
                        LabeledContent {
                            Text(verbatim: tool.tokens.formatted())
                        } label: {
                            Text(verbatim: tool.name).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            }
            Divider()
            Text("Already included in the total").font(.caption).foregroundStyle(.secondary)
            LabeledContent("Subagents", value: input.delegated.formatted())
            LabeledContent("Retries", value: input.retries.formatted())
            LabeledContent("Summaries", value: input.summaries.formatted())
            Text("These categories can overlap.").font(.caption).foregroundStyle(.secondary)
        }.monospacedDigit()
    }

    private func category(_ label: LocalizedStringKey, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                Spacer()
                let fraction = Double(count) / Double(max(1, input.total))
                Text(verbatim: fraction.formatted(.percent.precision(.fractionLength(1)))).foregroundStyle(.secondary)
                Text(verbatim: count.formatted())
            }
            ProgressView(value: Double(count), total: Double(max(1, input.total)))
        }
    }
}
