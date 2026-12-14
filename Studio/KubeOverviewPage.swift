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

/// The Overview page of a cluster: nodes, pods, CPU and memory on one strip with their lines over time, then the
/// health of each kind of workload, recent warnings, and requests and limits folded.
struct KubeOverviewPage: View {
    @Bindable var cluster: KubeCluster
    let open: (KubeLink) -> Void

    private var state: KubeOverviewState { cluster.overview }
    @AppStorage("KubeOverviewShowsCapacity") private var showsCapacity = false
    private var overview: KubeOverview { state.overview }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            // Nodes, pods, CPU and memory lead, as a database's Overview does; the form under them scrolls.
            OverviewStrip(figures: figures)
                .padding(.horizontal, 20)
                .padding(.top, 14)
            Form {
                if let error = state.error {
                    Section { SQLProblem(text: error) }
                }
                Section("Workloads") {
                    ForEach(KubeOverview.workloadKinds) { workload($0) }
                }
                warnings
                Section(isExpanded: $showsCapacity) {
                    resource("CPU", overview.cpu, format: KubeUsage.cores)
                    resource("Memory", overview.memory, format: KubeUsage.binary)
                    if !cluster.namespace.isEmpty {
                        Text("Usage, requests and limits of the pods in \(cluster.namespace).").font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Requests and Limits")
                }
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
            Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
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

    /// The four numbers on top: nodes ready, pods running of what the nodes allow, CPU and memory used of what they
    /// give — orange from 75%, red from 90%.
    private var figures: [OverviewFigure] {
        func alarm(_ share: Double?) -> Color? {
            guard let share else { return nil }
            return share >= 0.9 ? StudioColor.failure : share >= 0.75 ? .orange : nil
        }
        func used(_ id: String, _ title: String, _ resource: KubeOverview.Resource, _ format: (Double) -> String, _ points: [Double]) -> OverviewFigure {
            let share = resource.usage.flatMap { resource.allocatable > 0 ? $0 / resource.allocatable : nil }
            return OverviewFigure(
                id: id, title: title,
                value: resource.usage.map(format) ?? (overview.metricsAvailable == false ? String(localized: "No metrics") : "—"),
                detail: resource.allocatable > 0 ? String(localized: "of \(format(resource.allocatable))") : "",
                alarm: alarm(share), fill: share, points: points)
        }
        let nodes = overview.nodes
        let pods = overview.pods
        return [
            OverviewFigure(id: "nodes", title: String(localized: "Nodes ready"),
                           value: nodes.map { "\($0.ready)" } ?? "—",
                           detail: nodes.map { String(localized: "of \($0.total)") } ?? "",
                           alarm: nodes.map { $0.ready < $0.total ? .orange : nil } ?? nil),
            OverviewFigure(id: "pods", title: String(localized: "Pods running"),
                           value: pods.map { "\($0.running)" } ?? "—",
                           detail: pods.map { String(localized: "of \($0.allocatable)") } ?? "",
                           alarm: alarm(pods.flatMap { $0.allocatable > 0 ? Double($0.running) / Double($0.allocatable) : nil }),
                           fill: pods.flatMap { $0.allocatable > 0 ? Double($0.running) / Double($0.allocatable) : nil }),
            used("cpu", String(localized: "CPU"), overview.cpu, KubeUsage.cores, state.history.map(\.cpu)),
            used("memory", String(localized: "Memory"), overview.memory, KubeUsage.binary, state.history.map(\.memory)),
        ]
    }

    /// CPU or memory: requests and limits against what the nodes can give, and what they give.
    @ViewBuilder private func resource(_ title: LocalizedStringKey, _ resource: KubeOverview.Resource, format: @escaping (Double) -> String) -> some View {
        if resource.allocatable > 0 {
            LabeledContent {
                if let requests = resource.requests { meter(text: format(requests), value: requests, of: resource.allocatable) } else { waiting }
            } label: { Text("\(Text(title)) requests") }
            LabeledContent {
                if let limits = resource.limits { meter(text: format(limits), value: limits, of: resource.allocatable) } else { waiting }
            } label: { Text("\(Text(title)) limits") }
            LabeledContent {
                Text(verbatim: "\(format(resource.allocatable)) · \(format(resource.capacity))").monospacedDigit().foregroundStyle(.secondary)
            } label: { Text("\(Text(title)) allocatable · capacity") }
        } else {
            HStack { Spacer(); waiting; Spacer() }
        }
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
