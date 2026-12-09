import Kube
import StudioArt
import SwiftUI

/// A pod's, workload's or node's CPU and memory over time, as Lens charts them: from the cluster's Prometheus or
/// VictoriaMetrics when it has one — the last hour, 6 or 24 — else from the metrics server, sampled while it's open.
struct KubeMetricsView: View {
    let cluster: KubeCluster
    let kind: KubeKind
    let row: KubeRow
    let client: KubeClient

    enum Span: Int, CaseIterable, Identifiable {
        case hour = 1, sixHours = 6, day = 24
        var id: Int { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .hour: "1 hour"
            case .sixHours: "6 hours"
            case .day: "24 hours"
            }
        }
    }

    @AppStorage("KubeMetricsSpan") private var span = Span.hour
    @State private var cpu: [TrendChart.Point] = []
    @State private var memory: [TrendChart.Point] = []
    @State private var problem: String?
    @State private var reading = false

    private var target: KubeMetricsTarget {
        switch kind.id {
        case "nodes": .node(row.name)
        case "pods": .pod(namespace: row.namespace ?? "", name: row.name)
        default: .workload(namespace: row.namespace ?? "", name: row.name, kind: kind.id)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    switch cluster.metricsStore {
                    case .found(let source):
                        Label { Text(verbatim: source.service).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "chart.xyaxis.line") }
                            .foregroundStyle(.secondary)
                            .help(Text("Read from \(source.title) through the API server"))
                        Spacer()
                        Picker("Span", selection: $span) {
                            ForEach(Span.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    case .none:
                        Text(kind.id == "pods" || kind.id == "nodes"
                             ? "No Prometheus or VictoriaMetrics in the cluster: the metrics server's figures, since this opened."
                             : "No Prometheus or VictoriaMetrics in the cluster to chart its pods with.")
                            .foregroundStyle(.secondary)
                        Spacer()
                    case .unknown, .looking:
                        Text("Looking for a metrics store…").foregroundStyle(.secondary)
                        Spacer()
                    }
                    if reading { ProgressView().controlSize(.small) }
                }
                .font(.callout)
                .controlSize(.small)
                if let problem {
                    Label { Text(verbatim: problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .foregroundStyle(StudioColor.failure)
                        .font(.callout)
                }
                TrendChart(title: "CPU", series: [.init(name: String(localized: "Cores"), color: StudioColor.accent, points: cpu)],
                           format: KubeUsage.cores, height: 150)
                TrendChart(title: "Memory", series: [.init(name: String(localized: "Working set"), color: StudioColor.waiting, points: memory)],
                           format: KubeUsage.binary, height: 150)
            }
            .padding(12)
        }
        .task(id: "\(row.id)|\(span.rawValue)") { await follow() }
    }

    /// Reads the store every minute, or samples the metrics server every 15 seconds.
    private func follow() async {
        cpu = []
        memory = []
        await cluster.findMetricsStore()
        while !Task.isCancelled {
            if case .found(let source) = cluster.metricsStore {
                await read(source)
                try? await Task.sleep(for: .seconds(60))
            } else {
                await sample()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func read(_ source: KubeMetricsSource) async {
        reading = true
        defer { reading = false }
        let seconds = TimeInterval(span.rawValue * 3600)
        // About 120 points whatever the span.
        let step = max(60, seconds / 120)
        do {
            async let cores = client.metrics(target.cpuQuery, from: source, span: seconds, step: step)
            async let bytes = client.metrics(target.memoryQuery, from: source, span: seconds, step: step)
            cpu = try await cores.map { TrendChart.Point(time: $0.time, value: $0.value) }
            memory = try await bytes.map { TrendChart.Point(time: $0.time, value: $0.value) }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func sample() async {
        guard kind.id == "pods" || kind.id == "nodes" else { return }
        let key = kind.id == "pods" ? "\(row.namespace ?? "")/\(row.name)" : "/\(row.name)"
        guard let usage = await client.usage(kind, namespace: kind.id == "pods" ? row.namespace : nil)?[key] else { return }
        let now = Date.now
        cpu = (cpu + [TrendChart.Point(time: now, value: usage.millicores / 1000)]).suffix(240)
        memory = (memory + [TrendChart.Point(time: now, value: usage.bytes)]).suffix(240)
    }
}
