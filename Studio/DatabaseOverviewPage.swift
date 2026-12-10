import Databases
import MCPKit
import Observation
import StudioArt
import SwiftUI

/// A database server's Overview page, whatever the engine: what it reads is kept while the user goes elsewhere,
/// read again every few seconds while the page is open; four numbers lead with their lines over the last ten minutes.
@MainActor
@Observable
final class DatabaseOverviewState {
    private(set) var overview: DatabaseOverview?
    /// The read before, for the counters' rates.
    private(set) var previous: DatabaseOverview?
    private(set) var error: String?
    private(set) var isLoading = false
    var refreshesItself = true
    var stopping: DatabaseOverview.Operation?
    private(set) var stopError: String?
    /// Each metric's points: per second for a counter, the value itself otherwise.
    private(set) var history: [String: [TrendChart.Point]] = [:]
    static let historyLength = 120
    static let operationsKey = "op.*"

    func load(_ read: @escaping @MainActor () async throws -> DatabaseOverview) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let read = try await read()
            previous = overview
            overview = read
            error = nil
            for metric in read.metrics {
                guard let value = metric.counter != nil ? rate(metric) : metric.amount else { continue }
                history[metric.id, default: []].append(TrendChart.Point(time: read.readAt, value: value))
                if history[metric.id]!.count > Self.historyLength { history[metric.id]!.removeFirst() }
            }
            // Every operation per second together, for the page's one figure of how busy the server is.
            let operations = read.metrics.filter { $0.group == "op" }.compactMap(rate)
            if !operations.isEmpty {
                history[Self.operationsKey, default: []].append(TrendChart.Point(time: read.readAt, value: operations.reduce(0, +)))
                if history[Self.operationsKey]!.count > Self.historyLength { history[Self.operationsKey]!.removeFirst() }
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stop(_ operation: DatabaseOverview.Operation, with kill: @escaping @MainActor (String) async throws -> Void,
              then read: @escaping @MainActor () async throws -> DatabaseOverview) {
        Task {
            do {
                try await kill(operation.id)
                stopError = nil
            } catch {
                stopError = error.localizedDescription
            }
            await load(read)
        }
    }

    /// Per second between the last two reads, for a counter.
    func rate(_ metric: DatabaseOverview.Metric) -> Double? {
        guard let counter = metric.counter, let previous, let overview,
              let before = previous.metrics.first(where: { $0.id == metric.id })?.counter else { return nil }
        let seconds = overview.readAt.timeIntervalSince(previous.readAt)
        guard seconds > 0.5, counter >= before else { return nil }
        return (counter - before) / seconds
    }
}

struct DatabaseOverviewPage: View {
    @Bindable var state: DatabaseOverviewState
    /// The connection is read-only: operations aren't stopped from here.
    let readOnly: Bool
    let read: @MainActor () async throws -> DatabaseOverview
    /// Stops an operation by its id; nil where the engine can't.
    var kill: (@MainActor (String) async throws -> Void)?
    /// Loads a dump into the server (mongorestore, psql, …); nil where the connection is read-only.
    var restore: (@MainActor () -> Void)?
    @AppStorage("OverviewShowsAllMetrics") private var showsAllMetrics = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let overview = state.overview {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let error = state.error {
                            Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(StudioColor.failure)
                        }
                        let figures = keyFigures(overview.metrics)
                        if !figures.isEmpty { keyStrip(figures) }
                        let alerts = overview.metrics.filter { ($0.tone == .warning || $0.tone == .bad) && !figures.map(\.id).contains($0.id) }
                        if !alerts.isEmpty { alertChips(alerts) }
                        if let operations = overview.operations { self.operations(operations) }
                        if !overview.nodes.isEmpty { cluster(overview.nodes) }
                        ForEach(overview.tables) { table in self.table(table) }
                        let rest = overview.metrics.filter { $0.id != "uptime" }
                        if rest.count > figures.count {
                            DisclosureGroup(isExpanded: $showsAllMetrics) {
                                metrics(rest).padding(.top, 8)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("All metrics").font(.headline)
                                    Text(verbatim: "\(rest.count)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        // Notes last: one that changes as the page reads again moves nothing above it.
                        if !overview.notes.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(overview.notes, id: \.self) { note in
                                    Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // A new read changes numbers in place; nothing slides or fades.
                    .transaction { $0.animation = nil }
                }
            } else if let error = state.error {
                SQLProblem(text: error)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: state.refreshesItself) {
            await state.load(read)
            while state.refreshesItself, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                await state.load(read)
            }
        }
        .confirmationDialog("Stop this operation?", isPresented: Binding(get: { state.stopping != nil }, set: { if !$0 { state.stopping = nil } })) {
            Button("Stop", role: .destructive) {
                if let operation = state.stopping, let kill { state.stop(operation, with: kill, then: read) }
            }
        } message: {
            Text(verbatim: String(state.stopping?.text.prefix(400) ?? ""))
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(.secondary)
            Text("Overview").font(.headline)
            if let title = state.overview?.title { Text(verbatim: title).foregroundStyle(.secondary).lineLimit(1) }
            if readOnly { ReadOnlyBadge() }
            if let uptime = state.overview?.metrics.first(where: { $0.id == "uptime" }) {
                Text("up \(uptime.value)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let read = state.overview?.readAt {
                Text("Read \(read.formatted(date: .omitted, time: .standard))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if let restore {
                Button("Restore a Dump…", systemImage: "square.and.arrow.down") { restore() }
                    .help("Load a dump into this server")
            }
            Toggle("Every 5 s", isOn: $state.refreshesItself)
                .toggleStyle(.checkbox)
                .help("Read the server again every 5 seconds while this page is open")
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await state.load(read) } }
                .disabled(state.isLoading)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Numbers

    private func metrics(_ metrics: [DatabaseOverview.Metric]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 10)], alignment: .leading, spacing: 10) {
            ForEach(metrics) { metric in card(metric) }
        }
    }

    /// A number's card under All metrics, the same height whatever it holds: the title, the value (a rate for a counter —
    /// a dash until the second read gives one), a line under it, and a bar where there is a share, its line otherwise.
    private func card(_ metric: DatabaseOverview.Metric) -> some View {
        let rate = state.rate(metric)
        let value = metric.counter != nil ? rate.map { rateText($0, of: metric) } ?? "—" : metric.value
        let under = metric.counter != nil ? String(localized: "\(metric.value) since start") : metric.detail ?? ""
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: shown(metric.title))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.system(size: 21, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(color(metric.tone))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(verbatim: under.isEmpty ? " " : under)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.top, 1)
            Spacer(minLength: 4)
            if let fill = metric.fill {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(StudioColor.track)
                        Capsule().fill(metric.tone == .warning || metric.tone == .bad ? color(metric.tone) : StudioColor.accent)
                            .frame(width: max(3, geometry.size.width * min(1, fill)))
                    }
                }
                .frame(height: 3)
            } else {
                Sparkline(values: (state.history[metric.id] ?? []).map(\.value),
                          tint: metric.tone == .warning || metric.tone == .bad ? color(metric.tone) : StudioColor.accent)
                    .frame(height: 14)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .topLeading)
        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            // A thin edge in the card's tone when it wants attention.
            if metric.tone == .warning || metric.tone == .bad {
                UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10).fill(color(metric.tone)).frame(width: 3)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(StudioColor.hairline))
        .help(Text(verbatim: [shown(metric.title), metric.value, metric.detail].compactMap { $0 }.joined(separator: " · ")))
    }

    /// A title the engine gave, in the UI's language where the catalog has it.
    private func shown(_ title: String) -> String {
        Bundle.main.localizedString(forKey: title, value: title, table: nil)
    }

    // MARK: Key figures

    /// One of the four numbers at the top, with its line over the time the page has been open.
    struct KeyFigure: Identifiable {
        let id: String
        let title: String
        let value: String
        let detail: String
        let tone: DatabaseOverview.Metric.Tone
        let fill: Double?
        let points: [Double]
    }

    /// How many connections, how busy, what waits, how the cache does — whichever of these the engine reports, then
    /// its first other numbers, four at most.
    private func keyFigures(_ metrics: [DatabaseOverview.Metric]) -> [KeyFigure] {
        var figures: [KeyFigure] = []
        func add(_ metric: DatabaseOverview.Metric?) {
            guard let metric, figures.count < 4, !figures.contains(where: { $0.id == metric.id }) else { return }
            figures.append(figure(metric))
        }
        add(metrics.first { $0.id == "conn.current" })
        let operations = metrics.filter { $0.group == "op" }
        if !operations.isEmpty {
            let rates = operations.map { ($0, state.rate($0)) }
            let total = rates.compactMap(\.1).reduce(0, +)
            let busiest = rates.max { ($0.1 ?? 0) < ($1.1 ?? 0) }
            figures.append(KeyFigure(
                id: DatabaseOverviewState.operationsKey, title: String(localized: "Operations per second"),
                value: rates.contains { $0.1 != nil } ? total.formatted(.number.precision(.fractionLength(total < 10 ? 1 : 0))) : "—",
                detail: busiest.flatMap { metric, rate in rate.map { _ in shown(metric.title) } }.map { String(localized: "most: \($0)") } ?? "",
                tone: .normal, fill: nil, points: (state.history[DatabaseOverviewState.operationsKey] ?? []).map(\.value)))
        }
        add(metrics.first { $0.id == "queue" } ?? metrics.first { $0.id == "conn.blocked" })
        add(metrics.first { $0.id == "cachehit" } ?? metrics.first { $0.group == "mem" })
        for metric in metrics where metric.id != "uptime" && metric.group != "op" { add(metric) }
        return figures
    }

    private func figure(_ metric: DatabaseOverview.Metric) -> KeyFigure {
        let rate = state.rate(metric)
        let value = metric.counter != nil ? rate.map { rateText($0, of: metric) } ?? "—" : metric.value
        let detail = metric.counter != nil ? String(localized: "\(metric.value) since start") : metric.detail ?? ""
        return KeyFigure(id: metric.id, title: shown(metric.title), value: value, detail: detail, tone: metric.tone,
                         fill: metric.fill, points: (state.history[metric.id] ?? []).map(\.value))
    }

    private func keyStrip(_ figures: [KeyFigure]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                if index > 0 { Rectangle().fill(StudioColor.hairline).frame(width: 1) }
                keyTile(figure)
            }
        }
        .frame(height: 104)
        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(StudioColor.hairline))
    }

    private func keyTile(_ figure: KeyFigure) -> some View {
        let tint = figure.tone == .warning || figure.tone == .bad ? color(figure.tone) : StudioColor.accent
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: figure.title).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
            Text(verbatim: figure.value)
                .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(figure.tone == .normal || figure.tone == .good ? Color.primary : color(figure.tone))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(verbatim: figure.detail.isEmpty ? " " : figure.detail)
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let fill = figure.fill, figure.points.count < 2 {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(StudioColor.track)
                        Capsule().fill(tint).frame(width: max(3, geometry.size.width * min(1, fill)))
                    }
                }
                .frame(height: 3)
            } else {
                Sparkline(values: figure.points, tint: tint).frame(height: 22)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .help(Text(verbatim: [figure.title, figure.value, figure.detail].filter { !$0.isEmpty }.joined(separator: " · ")))
    }

    /// What wants attention besides the four: one chip each, in its tone.
    private func alertChips(_ alerts: [DatabaseOverview.Metric]) -> some View {
        FlowLayout(spacing: 6) {
            ForEach(alerts) { metric in
                let tone = color(metric.tone)
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption2)
                    Text(verbatim: shown(metric.title)).foregroundStyle(.secondary)
                    Text(verbatim: metric.counter != nil ? state.rate(metric).map { rateText($0, of: metric) } ?? metric.value : metric.value)
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(tone)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(tone.opacity(0.12), in: Capsule())
            }
        }
    }

    /// Bytes per second for byte counters, operations per second for the rest.
    private func rateText(_ rate: Double, of metric: DatabaseOverview.Metric) -> String {
        if metric.id.hasPrefix("net.") || metric.id.hasSuffix(".bytes") { return OverviewFormat.bytes(rate) + "/s" }
        return rate.formatted(.number.precision(.fractionLength(rate < 10 ? 1 : 0))) + "/s"
    }

    private func color(_ tone: DatabaseOverview.Metric.Tone) -> Color {
        switch tone {
        case .normal: .primary
        case .good: StudioColor.success
        case .warning: .orange
        case .bad: StudioColor.failure
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            if let detail { Text(verbatim: detail).font(.caption).foregroundStyle(.tertiary) }
        }
        .padding(.top, 4)
    }

    // MARK: Cluster

    private func cluster(_ nodes: [DatabaseOverview.Node]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Cluster")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(nodes) { node in ServerNodeRow(node: node, depth: 0) }
            }
            .padding(.vertical, 4)
            .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioColor.hairline))
        }
    }

    // MARK: Operations

    private func operations(_ operations: DatabaseOverview.Operations) -> some View {
        let long = operations.rows.filter { ($0.seconds ?? 0) >= operations.longSeconds }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Running now").font(.headline)
                Text(verbatim: long > 0 ? String(localized: "\(operations.rows.count) operations · \(long) longer than \(Int(operations.longSeconds)) s")
                                        : String(localized: "\(operations.rows.count) operations"))
                    .font(.caption).foregroundStyle(long > 0 ? Color.orange : .secondary)
                Spacer()
                if let stopError = state.stopError {
                    Text(verbatim: stopError).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(1).help(Text(verbatim: stopError))
                }
            }
            if operations.rows.isEmpty {
                note("Nothing runs on the server now besides this page.")
            } else {
                VStack(spacing: 0) {
                    ForEach(operations.rows.prefix(200)) { operation in
                        operationRow(operation, columns: operations.columns, long: (operation.seconds ?? 0) >= operations.longSeconds)
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    }
                }
                .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioColor.hairline))
            }
        }
    }

    /// The time first, the statement under it, the rest as small "label value" pairs.
    private func operationRow(_ operation: DatabaseOverview.Operation, columns: [String], long: Bool) -> some View {
        let pairs = Array(zip(columns, operation.cells))
        let middle = pairs.dropFirst().dropLast().filter { !$0.1.isEmpty }
        return HStack(alignment: .top, spacing: 10) {
            Text(verbatim: operation.cells.first ?? "")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(long ? Color.orange : .primary)
                .frame(width: 70, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    ForEach(Array(middle.enumerated()), id: \.offset) { _, pair in
                        HStack(spacing: 3) {
                            Text(verbatim: shown(pair.0)).foregroundStyle(.tertiary)
                            Text(verbatim: pair.1).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .font(.caption)
                    }
                }
                Text(verbatim: pairs.last?.1 ?? "")
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: operation.text))
            Button { copy(operation.text) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy the statement")
            if kill != nil, !readOnly, operation.stoppable {
                Button { state.stopping = operation } label: { Image(systemName: "stop.circle") }
                    .buttonStyle(.borderless)
                    .help("Stop this operation")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(long ? Color.orange.opacity(0.07) : .clear)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Tables

    private func table(_ table: DatabaseOverview.Table) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: shown(table.title)).font(.headline)
                Text(verbatim: "\(table.rows.count)").font(.caption).foregroundStyle(.secondary)
            }
            if table.rows.isEmpty {
                note("None.")
            } else {
                QueryTableView(table: QueryTable(columns: table.columns, rows: table.rows.map { $0.map(Optional.some) }), picked: .constant(nil))
                    .frame(height: min(CGFloat(table.rows.count) * 22 + 34, 320))
                    .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioColor.hairline))
            }
        }
    }
}

/// A part of the cluster with what's under it, open by default down to the members.
private struct ServerNodeRow: View {
    let node: DatabaseOverview.Node
    let depth: Int
    @State private var isOpen = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if node.children.isEmpty {
                    Color.clear.frame(width: 12)
                } else {
                    Button { isOpen.toggle() } label: {
                        Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0)).font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 12)
                }
                Circle().fill(color).frame(width: 7, height: 7)
                Text(verbatim: node.name).font(.system(size: 12, weight: depth == 0 ? .semibold : .regular, design: depth == 0 ? .default : .monospaced))
                    .lineLimit(1)
                    .textSelection(.enabled)
                MongoBadge(text: node.role, tint: roleTint)
                Text(verbatim: node.details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(Text(verbatim: node.details.joined(separator: "\n")))
                Spacer(minLength: 0)
            }
            .padding(.leading, 10 + CGFloat(depth) * 18)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            if isOpen {
                ForEach(node.children) { child in ServerNodeRow(node: child, depth: depth + 1) }
            }
        }
    }

    private var color: Color {
        switch node.health {
        case .good: StudioColor.success
        case .warning: .orange
        case .bad: StudioColor.failure
        case .unknown: Color.secondary.opacity(0.5)
        }
    }

    private var roleTint: Color {
        switch node.role {
        case "PRIMARY", "primary", "master", "leader": StudioColor.accent
        default: .secondary
        }
    }
}
