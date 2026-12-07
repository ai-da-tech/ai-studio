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

/// The Overview page of a cluster: nodes, pod capacity, CPU and memory rings, usage over time, workloads, warnings.
struct KubeOverviewPage: View {
    @Bindable var cluster: KubeCluster
    let open: (KubeLink) -> Void

    private var state: KubeOverviewState { cluster.overview }
    private var overview: KubeOverview { state.overview }
    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = state.error {
                        SQLProblem(text: error)
                    }
                    LazyVGrid(columns: columns, spacing: 14) {
                        tile("Nodes", value: overview.nodes.map { "\($0.total)" }, detail: overview.nodes.map { String(localized: "/ \($0.ready) ready") })
                        tile("Pod Capacity", value: overview.workloads["pods"].map { _ in "\(overview.pods?.running ?? 0)" },
                             detail: overview.pods.map { String(localized: "/ \($0.allocatable) allocatable") })
                        ring("CPU", overview.cpu, format: KubeUsage.cores)
                        ring("Memory", overview.memory, format: KubeUsage.binary)
                    }
                    sectionTitle("Usage", note: overview.metricsAvailable == false ? "This cluster has no metrics server." : "metrics-server · since the page was opened")
                    LazyVGrid(columns: columns, spacing: 14) {
                        chart("CPU usage", keyPath: \.cpu, color: StudioColor.accent, format: KubeUsage.cores)
                        chart("Memory usage", keyPath: \.memory, color: StudioColor.waiting, format: KubeUsage.binary)
                    }
                    sectionTitle("Workloads", note: nil)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                        ForEach(KubeOverview.workloadKinds) { kind in
                            workload(kind)
                        }
                    }
                    sectionTitle("Warnings", note: nil)
                    warnings
                }
                .padding(16)
            }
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
            Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(.secondary)
            Text("Overview").font(.headline)
            Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
            if case .connected(let version) = cluster.state {
                Text(verbatim: "\(cluster.context.server.host() ?? "") · \(version)").foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
            Picker("Namespace", selection: $cluster.namespace) {
                if cluster.namespaceFilter.isEmpty { Text("All namespaces").tag("") } else { Text("All allowed").tag("") }
                ForEach(cluster.namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .frame(maxWidth: 260)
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

    private func card<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold))
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioColor.hairline, lineWidth: 0.5))
    }

    private func waiting() -> some View {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 40)
    }

    private func tile(_ title: LocalizedStringKey, value: String?, detail: String?) -> some View {
        card(title) {
            if let value {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: value).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                    if let detail { Text(verbatim: detail).font(.title3).foregroundStyle(.secondary) }
                }
            } else {
                waiting()
            }
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey, note: LocalizedStringKey?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).textCase(.uppercase).tracking(0.8).foregroundStyle(.secondary)
            Spacer()
            if let note { Text(note).font(.caption).foregroundStyle(.tertiary) }
        }
        .padding(.top, 6)
    }

    /// Three rings against what the nodes can give: usage outside, requests, limits inside; the usage share in the middle.
    private func ring(_ title: String, _ resource: KubeOverview.Resource, format: @escaping (Double) -> String) -> some View {
        let scope = cluster.namespace.isEmpty ? "" : " · \(cluster.namespace)"
        return card(LocalizedStringKey(String(localized: String.LocalizationValue(title)) + scope)) {
            if resource.allocatable > 0 {
                HStack(spacing: 22) {
                    ZStack {
                        ringArc(resource.usage, of: resource.allocatable, color: StudioColor.accent, size: 128)
                        ringArc(resource.requests, of: resource.allocatable, color: .orange, size: 100)
                        ringArc(resource.limits, of: resource.allocatable, color: StudioColor.failure, size: 72)
                        Text(verbatim: resource.usage.map { "\(Int(($0 / resource.allocatable * 100).rounded()))%" } ?? "—")
                            .font(.system(size: 17, weight: .semibold))
                            .monospacedDigit()
                    }
                    .frame(width: 136, height: 136)
                    VStack(alignment: .leading, spacing: 7) {
                        legend("Usage", resource.usage.map(format), StudioColor.accent)
                        legend("Requests", resource.requests.map(format), .orange)
                        legend("Limits", resource.limits.map(format), StudioColor.failure)
                        legend("Allocatable", format(resource.allocatable), .secondary)
                        legend("Capacity", format(resource.capacity), Color.secondary.opacity(0.5))
                    }
                }
            } else {
                waiting()
            }
        }
    }

    private func ringArc(_ value: Double?, of total: Double, color: Color, size: CGFloat) -> some View {
        ZStack {
            Circle().stroke(StudioColor.track, lineWidth: 9)
            Circle()
                .trim(from: 0, to: min(1, max(0, (value ?? 0) / total)))
                .stroke(color, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size - 9, height: size - 9)
        .animation(.easeOut(duration: 0.4), value: value)
    }

    private func legend(_ title: LocalizedStringKey, _ value: String?, _ color: Color) -> some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value ?? "…").monospacedDigit()
        }
        .font(.system(size: 12.5))
    }

    private func chart(_ title: LocalizedStringKey, keyPath: KeyPath<KubeOverviewState.Point, Double>, color: Color, format: @escaping (Double) -> String) -> some View {
        card(title) {
            if state.history.isEmpty {
                if overview.metricsAvailable == false {
                    Text("No metrics server.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    waiting().frame(minHeight: 120)
                }
            } else {
                // One reading is drawn as a level line over the last minute, as the next ones will extend it.
                let points = state.history.count == 1
                    ? [KubeOverviewState.Point(time: state.history[0].time.addingTimeInterval(-60), cpu: state.history[0].cpu, memory: state.history[0].memory)] + state.history
                    : state.history
                Chart(points) { point in
                    AreaMark(x: .value("Time", point.time), y: .value("Usage", point[keyPath: keyPath]))
                        .foregroundStyle(color.opacity(0.22))
                    LineMark(x: .value("Time", point.time), y: .value("Usage", point[keyPath: keyPath]))
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel { Text(verbatim: value.as(Double.self).map(format) ?? "") }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                }
                .frame(height: 140)
                if let last = state.history.last {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                        Text("current \(format(last[keyPath: keyPath]))").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                }
            }
        }
    }

    private func workload(_ kind: KubeKind) -> some View {
        card(LocalizedStringKey(kind.title)) {
            if let health = overview.workloads[kind.id] {
                Button {
                    open(KubeLink(kind: kind.id, name: "", namespace: nil))
                } label: {
                    Text(verbatim: "\(health.total)").font(.system(size: 30, weight: .semibold)).monospacedDigit()
                }
                .buttonStyle(.plain)
                GeometryReader { geometry in
                    let total = max(1, health.total)
                    HStack(spacing: 2) {
                        if health.total == 0 {
                            Capsule().fill(StudioColor.track)
                        } else {
                            segment(health.ok, of: total, width: geometry.size.width, color: StudioColor.success)
                            segment(health.warning, of: total, width: geometry.size.width, color: .orange)
                            segment(health.failure, of: total, width: geometry.size.width, color: StudioColor.failure)
                        }
                    }
                }
                .frame(height: 7)
                HStack(spacing: 10) {
                    if health.ok > 0 { Text("\(health.ok) ok").foregroundStyle(StudioColor.success) }
                    if health.warning > 0 { Text("\(health.warning) pending").foregroundStyle(.orange) }
                    if health.failure > 0 { Text("\(health.failure) failing").foregroundStyle(StudioColor.failure) }
                    if health.total == 0 { Text("None").foregroundStyle(.tertiary) }
                }
                .font(.system(size: 12.5))
            } else {
                waiting()
            }
        }
    }

    @ViewBuilder private func segment(_ count: Int, of total: Int, width: CGFloat, color: Color) -> some View {
        if count > 0 {
            Capsule().fill(color).frame(width: max(4, (width - 4) * CGFloat(count) / CGFloat(total)))
        }
    }

    @ViewBuilder private var warnings: some View {
        if let warnings = overview.warnings {
            if warnings.isEmpty {
                card("Recent warnings") {
                    Text("No warnings in the last hour or so.").foregroundStyle(.secondary)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(warnings) { warning in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: warning.reason)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .foregroundStyle(.orange)
                                .background(Color.orange.opacity(0.15), in: Capsule())
                            VStack(alignment: .leading, spacing: 2) {
                                if let link = warning.object.link {
                                    Button { open(link) } label: {
                                        Text(verbatim: warning.object.text).foregroundStyle(StudioColor.accent)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Text(verbatim: warning.object.text)
                                }
                                Text(verbatim: warning.message).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                            }
                            Spacer(minLength: 0)
                            if warning.count > 1 { Text(verbatim: "×\(warning.count)").foregroundStyle(.secondary).monospacedDigit() }
                            Text(verbatim: warning.time).foregroundStyle(.tertiary).monospacedDigit()
                        }
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline.opacity(0.6)).frame(height: 0.5) }
                    }
                }
                .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioColor.hairline, lineWidth: 0.5))
            }
        } else {
            waiting()
        }
    }
}
