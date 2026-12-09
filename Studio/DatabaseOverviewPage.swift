import Databases
import MCPKit
import Observation
import StudioArt
import SwiftUI

/// A database server's Overview page, whatever the engine: what it reads is kept while the user goes elsewhere,
/// read again every few seconds while the page is open, and charted over the last ten minutes.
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
                        if !overview.metrics.isEmpty { metrics(overview.metrics) }
                        charts(overview.metrics)
                        if !overview.nodes.isEmpty { cluster(overview.nodes) }
                        if let operations = overview.operations { self.operations(operations) }
                        ForEach(overview.tables) { table in self.table(table) }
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

    /// A number's card, the same height whatever it holds: the title, the value (a rate for a counter — a dash until
    /// the second read gives one), a line under it, and a bar where there is a share to show.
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
            Spacer(minLength: 6)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(StudioColor.track)
                    Capsule().fill(color(metric.tone == .normal ? .good : metric.tone))
                        .frame(width: max(3, geometry.size.width * min(1, metric.fill ?? 0)))
                }
            }
            .frame(height: 3)
            .opacity(metric.fill == nil ? 0 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 88, maxHeight: 88, alignment: .topLeading)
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

    // MARK: Charts

    /// The metrics with a history, a chart for each group: operations per second, network, connections, memory.
    @ViewBuilder private func charts(_ metrics: [DatabaseOverview.Metric]) -> some View {
        let palette: [Color] = [StudioColor.accent, StudioColor.success, .orange, StudioColor.waiting, StudioColor.spark, .pink, .teal]
        let groups = metrics.reduce(into: [(String, [DatabaseOverview.Metric])]()) { groups, metric in
            // Every metric that will have points gets its chart from the first read, so none appears later.
            guard metric.counter != nil || metric.amount != nil else { return }
            if let index = groups.firstIndex(where: { $0.0 == metric.group }) { groups[index].1.append(metric) } else { groups.append((metric.group, [metric])) }
        }
        if !groups.isEmpty {
            sectionTitle("Activity", detail: String(localized: "since this page opened"))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(groups, id: \.0) { group, members in
                    TrendChart(title: chartTitle(group, members),
                               series: members.enumerated().map { index, metric in
                                   TrendChart.Series(name: shown(metric.title), color: palette[index % palette.count], points: state.history[metric.id] ?? [])
                               },
                               format: chartFormat(group, members),
                               height: 130)
                }
            }
        }
    }

    private func chartTitle(_ group: String, _ members: [DatabaseOverview.Metric]) -> LocalizedStringKey {
        switch group {
        case "op": "Operations per second"
        case "net": "Network per second"
        case "mem": "Memory"
        case "conn": "Connections"
        case "rows": "Rows per second"
        case "keys": "Keys per second"
        default: LocalizedStringKey(shown(members.first?.title ?? group))
        }
    }

    private func chartFormat(_ group: String, _ members: [DatabaseOverview.Metric]) -> (Double) -> String {
        switch group {
        case "net": { OverviewFormat.bytes($0) + "/s" }
        case "mem": { OverviewFormat.bytes($0) }
        default:
            members.contains { $0.counter != nil }
                ? { $0.formatted(.number.precision(.fractionLength($0 < 10 ? 1 : 0))) }
                : { $0.formatted(.number.notation(.compactName)) }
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
