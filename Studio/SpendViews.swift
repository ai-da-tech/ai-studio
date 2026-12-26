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
    var showsCount = true
    @AppStorage("usage.includeCache") private var includeCache = false
    @State private var showsDetail = false

    private struct Refresh: Equatable {
        let task: UUID
        let version: Int
        let workspace: ObjectIdentifier
    }

    @State private var loaded: Refresh?
    @State private var result: Result<[AgentSpend], Error> = .success([])

    var body: some View {
        let key = Refresh(task: task.id, version: workspace.spendVersion, workspace: ObjectIdentifier(workspace))
        HStack(spacing: 0) {
            if loaded?.task == key.task, loaded?.workspace == key.workspace { chip }
        }
        .task(id: key) {
            guard loaded != key else { return }
            let store = workspace.usage
            let snapshot = await Task.detached(priority: .userInitiated) {
                Result { try store?.spend(inTaskTree: key.task) ?? [] }
            }.value
            guard !Task.isCancelled else { return }
            result = snapshot
            loaded = key
        }
    }

    @ViewBuilder private var chip: some View {
        switch result {
        case .failure(let error):
            Image(systemName: "exclamationmark.triangle").help(error.localizedDescription)
        case .success(let spend) where !spend.isEmpty:
            let tokens = spend.reduce(0) { $0 + $1.tokens - (includeCache ? 0 : $1.cachedTokens) }
            Button {
                showsDetail.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                    if spend.contains(where: { $0.estimatedTokens > 0 }) {
                        GuessedMark(guessed: spend.reduce(0) { $0 + $1.estimatedTokens })
                    }
                    if showsCount { Text(verbatim: shortTokens(tokens)) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Spend on this task")
            .accessibilityValue(Text(verbatim: shortTokens(tokens)))
            .help(includeCache ? "Tokens including cache reads" : "Tokens excluding cache reads")
            .sheet(isPresented: $showsDetail) {
                TaskSpendDetail(workspace: workspace, task: task, width: nil, sheet: true)
            }
            #if DEBUG
            // `-StudioSheet taskSpend` opens it, for screenshots.
            .task { if DebugSheet.wants("taskSpend") { try? await Task.sleep(for: .seconds(1)); showsDetail = true } }
            #endif
        default: EmptyView()
        }
    }
}

/// Capture one set of calls for every section, including the timeline.
struct TaskSpendDetail: View {
    let workspace: TaskWorkspace
    let task: ProjectTask
    var width: CGFloat? = 420
    var sheet = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch Result(catching: { try workspace.report(for: task) }) {
        case .success(let data):
            TokenReport(tasks: data.0, records: data.1, answers: data.2, store: workspace.store, sheet: sheet).frame(width: width)
        case .failure(let error):
            VStack {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                if sheet { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }.padding()
        }
    }
}

struct TokenReport: View {
    let tasks: [ProjectTask]
    let records: [UsageRecord]
    let answers: Int
    let store: TaskStore?
    let sheet: Bool
    @Environment(\.dismiss) private var dismiss
    @AppStorage("usage.includeCache") private var includeCache = false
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
                    Button("Done") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.defaultAction)
                }
                .padding(18)
                .studioGlassBar()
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
            if counts.estimated > 0 {
                let guessed = counts.guessed(includingCache: includeCache)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    metric("Reported by agents", total(counts) - guessed)
                    metric("Estimated usage", guessed)
                }.font(.callout)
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
                metric("Usage records", records.count)
            }
            metric("Read anew", counts.fresh)
            metric("Written to the cache", counts.written)
            metric("Generated", counts.generated)
            metric(includeCache ? "From the cache" : "Cache reads (excluded)", counts.cached)
        }
        .font(.callout)
        .padding(.vertical, 4)
    }

    private func row<Label: View>(_ counts: TokenBreakdown, maxValue: Int, goal: Bool, @ViewBuilder label: () -> Label) -> some View {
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
                            Capsule().fill(goal ? StudioColor.accent : StudioColor.accent.opacity(0.6))
                                .frame(width: geo.size.width * CGFloat(total(counts)) / CGFloat(max(maxValue, 1)))
                        }
                }
                .frame(height: 4)
                .padding(.leading, goal ? 0 : 14)
            }
            .font(.callout)
            .contentShape(Rectangle())
        }
    }

    /// A model's tokens of one kind, for the bars.
    private struct Part: Identifiable {
        let model: String
        let kind: String
        let tokens: Int
        var id: String { model + kind }
    }

    /// Round marks from 0 past `most`: three or four of them, a step of 1, 2, 2.5 or 5 times a power of ten.
    static func marks(upTo most: Int) -> [Int] {
        if most <= 4 { return Array(0...max(1, most)) }
        let most = Double(most)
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


    private func legend(_ names: [String], colors: [Color]) -> some View {
        ViewThatFits(in: .horizontal) {
            FlowLayout(spacing: 8) { keys(names, colors: colors) }
            VStack(alignment: .leading, spacing: 4) { keys(names, colors: colors) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func keys(_ names: [String], colors: [Color]) -> some View {
        ForEach(names.indices, id: \.self) { index in
            HStack(spacing: 4) {
                Circle().fill(colors[index % colors.count]).frame(width: 8, height: 8)
                Text(verbatim: names[index]).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modelBars(_ models: [Series]) -> some View {
        let colors: [Color] = [.blue, .green, .orange, .purple]
        let kinds = [String(localized: "Read"), String(localized: "Into the cache"), String(localized: "From the cache"), String(localized: "Written")]
        let most = max(models.map { total($0.counts) }.max() ?? 0, 1)
        let marks = Self.marks(upTo: most)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                let last = index == models.count - 1
                let counts = model.counts
                DisclosureGroup {
                    metrics(counts).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: model.id).font(.code(-2)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        amount(counts).font(.caption)
                    }
                }
                Chart([Part(model: model.id, kind: kinds[0], tokens: counts.fresh),
                       Part(model: model.id, kind: kinds[1], tokens: counts.written),
                       Part(model: model.id, kind: kinds[2], tokens: includeCache ? counts.cached : 0),
                       Part(model: model.id, kind: kinds[3], tokens: counts.generated)]) { part in
                    BarMark(x: .value("Tokens", part.tokens), y: .value("Model", part.model), height: .fixed(12))
                        .foregroundStyle(by: .value("Kind", part.kind))
                }
                .chartForegroundStyleScale(domain: kinds, range: colors)
                .chartXScale(domain: 0...(marks.last ?? most))
                .chartYAxis(.hidden)
                .chartXAxis {
                    if last {
                        AxisMarks(values: marks) { value in
                            AxisGridLine()
                            AxisValueLabel(anchor: Self.labelAnchor(value.index, of: value.count)) {
                                if let count = value.as(Int.self) { Text(verbatim: shortTokens(count)) }
                            }
                        }
                    } else {
                        AxisMarks(values: marks) { _ in AxisGridLine() }
                    }
                }
                .chartLegend(.hidden)
                .frame(height: last ? 34 : 14)
            }
            legend(kinds.indices.compactMap { !includeCache && $0 == 2 ? nil : kinds[$0] },
                   colors: includeCache ? colors : [.blue, .green, .purple])
        }
    }

    private func summary(_ counts: TokenBreakdown) -> some View {
        let cached = includeCache ? counts.cached : 0
        return Group {
            if counts.written > 0 && !includeCache {
                Text("\(shortTokens(counts.fresh)) read + \(shortTokens(counts.written)) into the cache · \(shortTokens(counts.generated)) written")
            } else if counts.written > 0 {
                Text("\(shortTokens(counts.fresh)) read + \(shortTokens(counts.written)) into the cache + \(shortTokens(cached)) from it · \(shortTokens(counts.generated)) written")
            } else if cached > 0 {
                Text("\(shortTokens(counts.fresh)) read + \(shortTokens(cached)) cached · \(shortTokens(counts.generated)) written")
            } else {
                Text("\(shortTokens(counts.fresh)) read · \(shortTokens(counts.generated)) written")
            }
        }
        .font(.caption.monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
    }

    private func agentRow(_ agent: String, model: Series) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 2) {
                amount(model.counts)
                metrics(model.counts)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack(spacing: 8) {
                AgentAvatar(agentID: agent, size: 18)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        identity(agent, model: model.id)
                        Spacer()
                        GuessedMark(guessed: model.counts.guessed(includingCache: includeCache))
                        summary(model.counts)
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) {
                        identity(agent, model: model.id)
                        HStack(spacing: 3) {
                            GuessedMark(guessed: model.counts.guessed(includingCache: includeCache))
                            summary(model.counts)
                        }
                    }
                }
            }
        }
    }

    private func identity(_ agent: String, model: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: "@" + agent).font(.callout.weight(.medium))
            Text(verbatim: model).font(.code(-2)).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func details(_ counts: TokenBreakdown) -> some View {
        let models = groups(records, by: \.model)
        let tasksByID = Dictionary(grouping: records, by: \.taskID).mapValues(TokenBreakdown.init)
        let agents = Dictionary(grouping: records, by: \.agentID)
        let ranked = groups(records, by: \.agentID)
        return VStack(alignment: .leading, spacing: 12) {
            UsageAnalysisButton(source: .tasks(tasks, records, store))
            metrics(counts, summary: true)
            if tasks.count > 1 {
                Text("By task").font(.subheadline.weight(.semibold))
                let largest = tasksByID.values.map(total).max() ?? 0
                ForEach(tasks) { item in
                    let usage = tasksByID[item.id]
                    if let usage {
                        row(usage, maxValue: largest, goal: item.id == tasks.first?.id) { taskLabel(item) }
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
            Text("By model").font(.subheadline.weight(.semibold))
            modelBars(models)
            timeline(models.sorted { $0.id < $1.id })
            Divider()
            Text("By agent").font(.subheadline.weight(.semibold))
            ForEach(ranked) { agent in
                let share = Double(total(agent.counts)) / Double(max(1, total(counts)))
                row(agent.counts, maxValue: total(counts), goal: true) {
                    HStack {
                        AgentAvatar(agentID: agent.id, size: 18)
                        VStack(alignment: .leading) {
                            Text(verbatim: "@\(agent.id) · " + share.formatted(.percent.precision(.fractionLength(1))))
                            if let rows = agents[agent.id], let first = rows.first, rows.allSatisfy({ $0.model == first.model }) {
                                Text(verbatim: first.model).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let rows = agents[agent.id], Set(rows.map(\.model)).count > 1 {
                    ForEach(groups(rows, by: \.model)) { model in
                        agentRow(agent.id, model: model)
                    }
                }
            }
            Divider()
            DisclosureGroup("Usage history", isExpanded: $showCalls) {
                if showCalls {
                    Text("A record may combine multiple requests.").font(.caption).foregroundStyle(.secondary)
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
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { taskName(task) }.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { taskName(task) }
                }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func taskName(_ task: ProjectTask) -> some View {
        Text(verbatim: task.title)
        if let agent = task.assignee {
            Text(verbatim: "@" + agent).font(.caption).foregroundStyle(AgentLook.color(agent))
        }
    }

    @ViewBuilder private func timeline(_ models: [Series]) -> some View {
        if let start = records.first?.at, let end = records.last?.at, end > start {
            Text("Over time").font(.subheadline.weight(.semibold))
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
            .frame(height: 120)
            legend(models.map(\.id), colors: palette)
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
    @AppStorage("usage.includeCache") private var includeCache = false
    @State private var days = 0
    private struct Refresh: Equatable {
        let project: Project.ID
        let days: Int
        let version: Int
    }
    @State private var loaded: Refresh?
    @State private var result: Result<([AgentSpend], [TaskSpend]), Error>?
    static let fewTasks = 6

    private func count(_ total: Int, _ cached: Int) -> Int { total - (includeCache ? 0 : cached) }

    var body: some View {
        let key = Refresh(project: workspace.project.id, days: days, version: workspace.spendVersion)
        VStack(alignment: .leading, spacing: 8) {
            Picker("Period", selection: $days) {
                Text("This month").tag(0)
                Text("Last 7 days").tag(7)
                Text("Last 30 days").tag(30)
                Text("Last 90 days").tag(90)
            }
            Toggle("Include tokens read from cache", isOn: $includeCache).toggleStyle(.checkbox)
            let calendar = Calendar.current
            let start = days == 0 ? calendar.dateInterval(of: .month, for: .now)?.start
                : calendar.date(byAdding: .day, value: -days, to: .now)
            UsageAnalysisButton(source: .projects([workspace], start ?? .now))
            if loaded?.project == key.project, loaded?.days == key.days, let result {
                switch result {
                case .success(let data): rows(data.0, data.1)
                case .failure(let error): Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: key) {
            let usage = workspace.usage
            let snapshot = await Task.detached(priority: .utility) {
                Result {
                    let calendar = Calendar.current
                    let start = key.days == 0 ? calendar.dateInterval(of: .month, for: .now)?.start
                        : calendar.date(byAdding: .day, value: -key.days, to: .now)
                    return (try usage?.spend(ofProject: key.project, since: start ?? .now) ?? [],
                            try usage?.spendByTask(ofProject: key.project, since: start ?? .now) ?? [])
                }
            }.value
            guard !Task.isCancelled else { return }
            result = snapshot
            loaded = key
        }
    }

    private func rows(_ agents: [AgentSpend], _ source: [TaskSpend]) -> some View {
        let tasks = source.sorted { count($0.tokens, $0.cachedTokens) > count($1.tokens, $1.cachedTokens) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Total tokens").font(.headline)
                Spacer()
                if !tasks.isEmpty {
                    let total = tasks.reduce(0) { $0 + $1.tokens }
                    let cached = tasks.reduce(0) { $0 + $1.cachedTokens }
                    Text(verbatim: count(total, cached).formatted()).font(.callout.monospacedDigit()).textSelection(.enabled)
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
                        Text(verbatim: item.model).font(.code(-2)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        GuessedMark(guessed: item.estimatedTokens)
                        Text(verbatim: count(item.tokens, item.cachedTokens).formatted()).font(.callout.monospacedDigit())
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
                    .fixedSize(horizontal: false, vertical: true)
                    Group {
                        if !includeCache {
                            Text("\(shortTokens(item.inputTokens - item.cachedTokens)) read · \(shortTokens(item.outputTokens)) written")
                        } else {
                            Text("\(shortTokens(item.inputTokens - item.cachedTokens)) new · \(shortTokens(item.cachedTokens)) cached · \(shortTokens(item.outputTokens)) out")
                        }
                    }
                        .help(Text("\(shortTokens(item.cacheWriteTokens)) of the new ones written to the prompt cache"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                GuessedMark(guessed: item.estimatedTokens)
                Text(verbatim: count(item.tokens, item.cachedTokens).formatted()).font(.callout.monospacedDigit())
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
