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
            // Match the initial report, which excludes cache reads.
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
            .sheet(isPresented: $showsDetail) {
                TaskSpendDetail(workspace: workspace, task: task, width: nil, sheet: true)
            }
            #if DEBUG
            // `-StudioSheet taskSpend` opens it, for screenshots.
            .task { if DebugSheet.wants("taskSpend") { try? await Task.sleep(for: .seconds(1)); showsDetail = true } }
            #endif
        }
    }
}

/// Capture one set of calls for every section, including the timeline.
struct TaskSpendDetail: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    var width: CGFloat? = 420
    var sheet = false

    var body: some View {
        let tasks = [task] + workspace.subtaskTree(of: task.id)
        let records = workspace.usageRecords(for: tasks)
        let answers = tasks.reduce(0) { count, item in
            count + (workspace.entries[item.id] ?? (try? workspace.store?.entries(of: item.id)) ?? []).filter {
                if case .turn = $0.kind { true } else { false }
            }.count
        }
        TokenReport(tasks: tasks, records: records, answers: answers, sheet: sheet)
            .frame(width: width)
    }
}

private struct TokenReport: View {
    let tasks: [ProjectTask]
    let records: [UsageRecord]
    let answers: Int
    let sheet: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var includeCache = false
    @State private var showCalls = false

    private struct Series: Identifiable {
        let id: String
        let counts: TokenBreakdown
    }

    private struct Point: Identifiable {
        let model: String
        let at: Date
        let tokens: Int
        let id: Int
    }

    private func total(_ counts: TokenBreakdown) -> Int { counts.total(includingCache: includeCache) }

    private func groups(_ records: [UsageRecord], by key: KeyPath<UsageRecord, String>) -> [Series] {
        Dictionary(grouping: records, by: { $0[keyPath: key] }).map { Series(id: $0.key, counts: TokenBreakdown($0.value)) }
            .sorted { total($0.counts) == total($1.counts) ? $0.id < $1.id : total($0.counts) > total($1.counts) }
    }

    var body: some View {
        let counts = TokenBreakdown(records)
        if sheet {
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    header(counts)
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                .padding(18)
                Divider()
                ScrollView { details(counts).padding(18) }
                    .scrollIndicators(.visible)
            }
            .frame(minWidth: 480, idealWidth: 680, maxWidth: .infinity, minHeight: 340, idealHeight: 580, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                header(counts)
                details(counts)
            }
            .padding(16)
        }
    }

    private func header(_ counts: TokenBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tasks.count == 1 ? "Spend on this task" : "Spend on this task and its subtasks")
                .font(.headline).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline) {
                Text("Total tokens").font(.callout).foregroundStyle(.secondary)
                amount(counts).font(.title2.weight(.semibold))
            }
            Toggle("Include tokens read from cache", isOn: $includeCache)
                .toggleStyle(.checkbox).disabled(counts.cached == 0)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func amount(_ counts: TokenBreakdown) -> some View {
        HStack(spacing: 3) {
            GuessedMark(guessed: counts.guessed(includingCache: includeCache))
            Text(verbatim: total(counts).formatted()).monospacedDigit().textSelection(.enabled)
        }
        .fixedSize()
    }

    private func metric(_ key: LocalizedStringKey, _ number: Int) -> some View {
        GridRow {
            Text(key).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: number.formatted()).monospacedDigit().gridColumnAlignment(.trailing)
                .fixedSize().textSelection(.enabled)
        }
    }

    private func metrics(_ counts: TokenBreakdown, summary: Bool = false) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            if summary {
                metric("Agents' answers", answers)
                metric("Model calls", records.count)
            }
            metric("Read anew", counts.fresh)
            metric("Written to the cache", counts.written)
            metric("Generated", counts.generated)
            metric(includeCache ? "From the cache" : "Cache reads (excluded)", counts.cached)
        }
        .font(.callout)
        .padding(.vertical, 4)
    }

    private func row<Label: View>(_ counts: TokenBreakdown, maxValue: Int, @ViewBuilder label: () -> Label) -> some View {
        DisclosureGroup {
            metrics(counts).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    label().frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    amount(counts)
                }
                GeometryReader { geo in
                    Capsule().fill(StudioColor.track)
                        .overlay(alignment: .leading) {
                            Capsule().fill(StudioColor.accent)
                                .frame(width: geo.size.width * CGFloat(total(counts)) / CGFloat(max(maxValue, 1)))
                        }
                }
                .frame(height: 4)
            }
            .font(.callout)
            .contentShape(Rectangle())
        }
    }

    private func details(_ counts: TokenBreakdown) -> some View {
        let models = groups(records, by: \.model)
        let tasksByID = Dictionary(grouping: records, by: \.taskID).mapValues(TokenBreakdown.init)
        let agents = Dictionary(grouping: records, by: \.agentID)
        return VStack(alignment: .leading, spacing: 12) {
            metrics(counts, summary: true)
            if tasks.count > 1 {
                Divider()
                Text("By task").font(.headline)
                let largest = tasksByID.values.map(total).max() ?? 0
                ForEach(tasks) { item in
                    let usage = tasksByID[item.id]
                    if let usage {
                        row(usage, maxValue: largest) { taskLabel(item) }
                    } else {
                        HStack(alignment: .firstTextBaseline) {
                            taskLabel(item)
                            Spacer()
                            Text("No usage recorded").font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Divider()
            Text("By model").font(.headline)
            ForEach(models) { model in
                row(model.counts, maxValue: models.first.map { total($0.counts) } ?? 0) {
                    Text(verbatim: model.id).font(.code(-1))
                }
            }
            Divider()
            Text("By agent").font(.headline)
            let agentRows = groups(records, by: \.agentID)
            ForEach(agentRows) { agent in
                DisclosureGroup {
                    ForEach(groups(agents[agent.id] ?? [], by: \.model)) { model in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: model.id).font(.code(-1)).fixedSize(horizontal: false, vertical: true)
                            amount(model.counts)
                            metrics(model.counts)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } label: {
                    HStack {
                        AgentAvatar(agentID: agent.id, size: 18)
                        Text(verbatim: "@" + agent.id).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        amount(agent.counts)
                    }
                }
            }
            Divider()
            timeline(models)
            DisclosureGroup("Model call history", isExpanded: $showCalls) {
                if showCalls {
                    let titles = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.title) })
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(records) { record in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.at, format: .dateTime.day().month().hour().minute().second())
                                    .font(.caption).foregroundStyle(.secondary)
                                if let id = record.taskID, let title = titles[id] { Text(verbatim: title) }
                                Text(verbatim: "@" + record.agentID + " · " + record.model).font(.code(-1))
                                let usage = TokenBreakdown([record])
                                amount(usage)
                                metrics(usage)
                                Divider()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskLabel(_ task: ProjectTask) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if task.id == tasks.first?.id {
                Image(systemName: "flag.fill").foregroundStyle(.secondary)
                Text("This task").fontWeight(.medium)
            } else {
                StatusDot(status: task.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: task.title)
                    if let agent = task.assignee {
                        Text(verbatim: "@" + agent).font(.caption).foregroundStyle(AgentLook.color(agent))
                    }
                }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func timeline(_ models: [Series]) -> some View {
        if let start = records.first?.at, let end = records.last?.at, end > start {
            Text("Over time").font(.headline)
            let palette: [Color] = [.blue, .green, .orange, .purple, .red, .teal, .pink, .indigo]
            let times = [start, start.addingTimeInterval(end.timeIntervalSince(start) / 2), end]
            let format: Date.FormatStyle = Calendar.current.isDate(start, inSameDayAs: end)
                ? (end.timeIntervalSince(start) < 240 ? .dateTime.hour().minute().second() : .dateTime.hour().minute())
                : .dateTime.day().month().hour().minute()
            Chart(points(start: start, end: end)) { point in
                LineMark(x: .value("Time", point.at), y: .value("Tokens", point.tokens))
                    .foregroundStyle(by: .value("Model", point.model)).interpolationMethod(.stepEnd)
            }
            .chartForegroundStyleScale(domain: models.map(\.id), range: models.indices.map { palette[$0 % palette.count] })
            .chartLegend(.hidden)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel { if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) } }
            } }
            .chartXScale(domain: start...end)
            .chartXAxis { AxisMarks(values: times) { value in
                AxisGridLine()
                AxisValueLabel(format: format, anchor: value.index == 0 ? .topLeading : value.index == 2 ? .topTrailing : .top)
            } }
            .frame(height: 170)
            ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                HStack(alignment: .firstTextBaseline) {
                    Circle().fill(palette[index % palette.count]).frame(width: 8, height: 8)
                    Text(verbatim: model.id).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    amount(model.counts)
                }.font(.caption)
            }
        }
    }

    private func points(start: Date, end: Date) -> [Point] {
        var totals: [String: Int] = [:]
        var points: [Point] = []
        for record in records {
            if totals[record.model] == nil { points.append(Point(model: record.model, at: start, tokens: 0, id: points.count)) }
            totals[record.model, default: 0] += total(TokenBreakdown([record]))
            points.append(Point(model: record.model, at: record.at, tokens: totals[record.model]!, id: points.count))
        }
        for (model, count) in totals {
            points.append(Point(model: model, at: end, tokens: count, id: points.count))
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
