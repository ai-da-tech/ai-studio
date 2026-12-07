import Charts
import Databases
import Kube
import Observation
import StudioArt
import SwiftUI

/// A cluster's overview as it is read: each part is filled when its list arrives — nodes first (a few dozen),
/// then the workloads, then the pods (thousands, the largest) and the warnings — and usage is kept while it's open.
@MainActor
@Observable
final class KubeOverviewState {
    struct Point: Identifiable {
        let time: Date
        let cpu: Double
        let memory: Double
        var id: Date { time }
    }

    private(set) var overview = KubeOverview()
    private(set) var history: [Point] = []
    private(set) var error: String?
    private(set) var isLoading = false
    private var scope: String?

    /// Reads everything again; a change of namespace starts the history over.
    func load(_ client: KubeClient, namespace: String, filter: [String]) async {
        if scope != namespace {
            scope = namespace
            overview = KubeOverview()
            history = []
        }
        isLoading = true
        defer { isLoading = false }
        let namespaces: [String?] = !namespace.isEmpty ? [namespace] : filter.isEmpty ? [nil] : filter.map(Optional.some)
        let namespaced = !namespace.isEmpty || !filter.isEmpty
        func all(_ kind: KubeKind) async throws -> [JSONNode] {
            var items: [JSONNode] = []
            for name in namespaces { items += try await client.all(kind, namespace: name) }
            return items
        }
        do {
            let nodes = try await client.all(.nodes, namespace: nil)
            let nodeUsage = namespaced ? nil : await client.usage(.nodes, namespace: nil)
            guard !Task.isCancelled else { return }
            var next = overview
            next.take(nodes: nodes, usage: nodeUsage, namespaced: namespaced)
            overview = next
            for kind in KubeOverview.workloadKinds where kind != .pods {
                let items = (try? await all(kind)) ?? []
                guard !Task.isCancelled else { return }
                overview.take(kind, items: items)
            }
            let pods = try await all(.pods)
            var podUsage: [String: KubeUsage]?
            if namespaced {
                for name in namespaces {
                    if let part = await client.usage(.pods, namespace: name) { podUsage = (podUsage ?? [:]).merging(part) { $1 } }
                }
            }
            guard !Task.isCancelled else { return }
            overview.take(pods: pods, usage: podUsage, namespaced: namespaced)
            if let cpu = overview.cpu.usage, let memory = overview.memory.usage {
                history.append(Point(time: .now, cpu: cpu, memory: memory))
                if history.count > 120 { history.removeFirst(history.count - 120) }
            }
            var warnings: [JSONNode] = []
            for name in namespaces { warnings += (try? await client.warnings(namespace: name)) ?? [] }
            guard !Task.isCancelled else { return }
            overview.take(warnings: warnings)
            error = nil
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
}

/// The Overview page of a cluster as a grouped form: nodes and pods, CPU and memory against what the nodes give,
/// usage over time, the health of each kind of workload, recent warnings.
struct KubeOverviewPage: View {
    @Bindable var cluster: KubeCluster
    let open: (KubeLink) -> Void

    private var state: KubeOverviewState { cluster.overview }
    private var overview: KubeOverview { state.overview }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Form {
                if let error = state.error {
                    Section { SQLProblem(text: error) }
                }
                Section("Cluster") {
                    LabeledContent("Nodes") {
                        if let nodes = overview.nodes {
                            Text("\(nodes.ready) of \(nodes.total) ready")
                                .foregroundStyle(nodes.ready < nodes.total ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        } else { waiting }
                    }
                    LabeledContent("Pods") {
                        if let pods = overview.pods {
                            meter(text: String(localized: "\(pods.running) of \(pods.allocatable)"), value: Double(pods.running), of: Double(pods.allocatable))
                        } else { waiting }
                    }
                }
                resource("CPU", overview.cpu, format: KubeUsage.cores, keyPath: \.cpu, color: StudioColor.accent)
                resource("Memory", overview.memory, format: KubeUsage.binary, keyPath: \.memory, color: StudioColor.waiting)
                Section("Workloads") {
                    ForEach(KubeOverview.workloadKinds) { workload($0) }
                }
                warnings
            }
            .formStyle(.grouped)
        }
        .task(id: "\(cluster.namespace)|\(cluster.client != nil)") {
            guard let client = cluster.client else { return }
            while !Task.isCancelled {
                await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Overview").font(.headline)
            if case .connected(let version) = cluster.state {
                Text(verbatim: "\(cluster.context.server.host() ?? "") · \(version)").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Picker("Namespace", selection: $cluster.namespace) {
                if cluster.namespaceFilter.isEmpty { Text("All namespaces").tag("") } else { Text("All allowed").tag("") }
                ForEach(cluster.namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 240)
            Button {
                Task { if let client = cluster.client { await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) } }
            } label: {
                if state.isLoading { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.borderless)
            .help("Read again")
            .accessibilityLabel("Read again")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Parts

    private var waiting: some View {
        ProgressView().controlSize(.small)
    }

    /// A value with a thin capacity gauge beside it, orange from 75%, red from 90%.
    private func meter(text: String, value: Double?, of total: Double) -> some View {
        // Limits may promise more than the nodes have; the bar stops full, the figure says by how much.
        let ratio = total > 0 ? max(0, (value ?? 0) / total) : 0
        let share = min(1, ratio)
        return HStack(spacing: 10) {
            Text(verbatim: text).monospacedDigit().foregroundStyle(.secondary)
            KubeBar(ratio: share, tone: share >= 0.9 ? .failure : share >= 0.75 ? .warning : .info)
                .frame(width: 110, height: 5)
            Text(verbatim: value == nil ? "" : "\(Int((ratio * 100).rounded()))%")
                .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 38, alignment: .trailing)
        }
    }

    /// CPU or memory: usage, requests and limits against what the nodes can give, then its chart since the page opened.
    private func resource(_ title: LocalizedStringKey, _ resource: KubeOverview.Resource, format: @escaping (Double) -> String,
                          keyPath: KeyPath<KubeOverviewState.Point, Double>, color: Color) -> some View {
        Section {
            if resource.allocatable > 0 {
                LabeledContent("Usage") {
                    if let usage = resource.usage {
                        meter(text: format(usage), value: usage, of: resource.allocatable)
                    } else {
                        Text(overview.metricsAvailable == false ? "No metrics server" : "…").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Requests") {
                    if let requests = resource.requests { meter(text: format(requests), value: requests, of: resource.allocatable) } else { waiting }
                }
                LabeledContent("Limits") {
                    if let limits = resource.limits { meter(text: format(limits), value: limits, of: resource.allocatable) } else { waiting }
                }
                LabeledContent("Allocatable") { Text(verbatim: format(resource.allocatable)).monospacedDigit() }
                LabeledContent("Capacity") { Text(verbatim: format(resource.capacity)).monospacedDigit() }
                if !state.history.isEmpty { chart(keyPath: keyPath, color: color, format: format) }
            } else {
                HStack { Spacer(); waiting; Spacer() }
            }
        } header: {
            Text(title)
        } footer: {
            if !cluster.namespace.isEmpty {
                Text("Usage, requests and limits of the pods in \(cluster.namespace).").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func chart(keyPath: KeyPath<KubeOverviewState.Point, Double>, color: Color, format: @escaping (Double) -> String) -> some View {
        // One reading is drawn as a level line over the last minute, as the next ones will extend it.
        let points = state.history.count == 1
            ? [KubeOverviewState.Point(time: state.history[0].time.addingTimeInterval(-60), cpu: state.history[0].cpu, memory: state.history[0].memory)] + state.history
            : state.history
        return Chart(points) { point in
            AreaMark(x: .value("Time", point.time), y: .value("Usage", point[keyPath: keyPath]))
                .foregroundStyle(color.opacity(0.18))
            LineMark(x: .value("Time", point.time), y: .value("Usage", point[keyPath: keyPath]))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(format) ?? "") }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .frame(height: 110)
        .padding(.vertical, 4)
    }

    private func workload(_ kind: KubeKind) -> some View {
        Button {
            open(KubeLink(kind: kind.id, name: "", namespace: nil))
        } label: {
            LabeledContent {
                if let health = overview.workloads[kind.id] {
                    HStack(spacing: 12) {
                        if health.failure > 0 { status(health.failure, "failing", StudioColor.failure) }
                        if health.warning > 0 { status(health.warning, "pending", .orange) }
                        if health.ok > 0 { status(health.ok, "ok", StudioColor.success) }
                        Text(verbatim: "\(health.total)").monospacedDigit().frame(minWidth: 36, alignment: .trailing)
                    }
                    .foregroundStyle(.secondary)
                } else { waiting }
            } label: {
                Text(LocalizedStringKey(kind.title))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func status(_ count: Int, _ title: LocalizedStringKey, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: "\(count)").monospacedDigit()
            Text(title)
        }
    }

    @ViewBuilder private var warnings: some View {
        Section("Recent warnings") {
            if let warnings = overview.warnings {
                if warnings.isEmpty {
                    Text("No warnings in the last hour or so.").foregroundStyle(.secondary)
                } else {
                    ForEach(warnings) { warning in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Circle().fill(.orange).frame(width: 7, height: 7)
                                Text(verbatim: warning.reason).fontWeight(.medium)
                                if let link = warning.object.link {
                                    Button { open(link) } label: {
                                        Text(verbatim: warning.object.text).foregroundStyle(StudioColor.accent).lineLimit(1).truncationMode(.middle)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Text(verbatim: warning.object.text).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                if warning.count > 1 { Text(verbatim: "×\(warning.count)").foregroundStyle(.secondary).monospacedDigit() }
                                Text(verbatim: warning.time).foregroundStyle(.secondary).monospacedDigit()
                            }
                            Text(verbatim: warning.message).font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                                .padding(.leading, 15)
                        }
                    }
                }
            } else {
                HStack { Spacer(); waiting; Spacer() }
            }
        }
    }
}
