import Kube
import Observation
import StudioArt
import SwiftUI

/// A cluster's topology as the user left it: the namespace drawn, what was read for it, what the pointer is on.
@MainActor
@Observable
final class KubeTopologyState {
    var namespace = ""
    var topology: KubeTopology?
    var loading = false
    private var generation = 0
    var hovered: String?
    var focus: String?
    var search = ""

    func load(_ client: KubeClient) async {
        guard !namespace.isEmpty else { return }
        generation &+= 1
        let request = generation
        loading = true
        let read = await client.topology(namespace: namespace)
        guard generation == request else { return }
        if !Task.isCancelled, read.namespace == namespace {
            if let focus, !read.nodes.contains(where: { $0.id == focus }) { self.focus = nil }
            topology = read
        }
        loading = false
    }
}

/// How a namespace's objects hang together, as the kuberneties extension's topology draws it: ingresses, services,
/// workloads, their ReplicaSets and Jobs, pods, and the config and storage they use, in columns joined by lines.
/// Pointing at one lights up what it leads to and what leads to it; a click opens it in its list. Only read.
struct KubeTopologyPage: View {
    @Bindable var cluster: KubeCluster
    @Bindable var state: KubeTopologyState
    let open: (KubeLink) -> Void

    private static let cardWidth: CGFloat = 200
    private static let cardHeight: CGFloat = 42
    private static let rowGap: CGFloat = 8
    private static let columnGap: CGFloat = 60
    private static let headerHeight: CGFloat = 28
    private static let margin: CGFloat = 16

    /// The namespaces to choose from: the project's, else the cluster's.
    private var namespaces: [String] { cluster.namespaceFilter.isEmpty ? cluster.namespaces : cluster.namespaceFilter }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if let topology = state.topology, topology.namespace == state.namespace {
                    if !topology.failures.isEmpty {
                        DisclosureGroup("Could not load some Kubernetes resources") {
                            ScrollView {
                                ForEach(topology.failures.keys.sorted(), id: \.self) { kind in
                                    Text(verbatim: "\(kind): \(topology.failures[kind] ?? "")")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.frame(maxHeight: 140)
                        }.foregroundStyle(.orange).padding(8)
                    }
                    if topology.nodes.isEmpty && !topology.failures.isEmpty {
                        Spacer()
                    } else if topology.nodes.isEmpty {
                        Text("Nothing runs in \(state.namespace).").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        resourceSearch(topology)
                        graph(topology.focused(on: state.focus))
                    }
                } else if state.namespace.isEmpty && !cluster.namespaces.isEmpty && namespaces.isEmpty {
                    Text("No namespace to draw.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // Read again when the namespace changes, and once the cluster's namespaces are known. The namespace is the
        // cluster's, the one its lists show; with all of them chosen there, the drawing keeps one of its own.
        .task(id: "\(state.namespace)|\(cluster.namespace)|\(namespaces.count)|\(cluster.client != nil)") {
            if !cluster.namespace.isEmpty, namespaces.contains(cluster.namespace), state.namespace != cluster.namespace {
                state.namespace = cluster.namespace
                return
            }
            if state.namespace.isEmpty || !namespaces.contains(state.namespace) {
                let wanted = [cluster.namespace, "default"].first { !$0.isEmpty && namespaces.contains($0) } ?? namespaces.first ?? ""
                if wanted != state.namespace {
                    state.namespace = wanted
                    return
                }
            }
            guard let client = cluster.client else { return }
            await state.load(client)
        }
    }

    private func resourceSearch(_ topology: KubeTopology) -> some View {
        let matches = topology.nodes.filter { node in
            !state.search.isEmpty && (node.id.localizedCaseInsensitiveContains(state.search)
                || node.status.localizedCaseInsensitiveContains(state.search))
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Find a resource or status", text: $state.search)
                    .onSubmit { if let first = matches.first { focus(first.id) } }
                if let id = state.focus {
                    Text(verbatim: id).lineLimit(1).truncationMode(.middle).help(id)
                    Button("Show all resources") { focus(nil) }
                }
            }
            if !state.search.isEmpty {
                if matches.isEmpty { Text("No matching resources").foregroundStyle(.secondary) }
                else {
                    ScrollView(.horizontal) {
                        LazyHStack {
                            ForEach(matches) { node in
                                Button(node.id) { focus(node.id) }.buttonStyle(.bordered)
                            }
                        }
                    }.frame(height: 28)
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .onChange(of: state.namespace) { focus(nil) }
    }

    private func focus(_ id: String?) {
        state.focus = id
        state.hovered = nil
        state.search = ""
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted").foregroundStyle(.secondary)
            Text("Topology").font(.headline)
            Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
            Spacer()
            if let truncated = state.topology?.truncated {
                Text("\(KubeTopology.podLimit) of \(truncated) pods").foregroundStyle(.orange)
            }
            Picker("Namespace", selection: Binding(get: { state.namespace }, set: { state.namespace = $0; cluster.namespace = $0 })) {
                ForEach(namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .frame(maxWidth: 240)
            if state.loading {
                ProgressView().controlSize(.small)
            } else {
                Text(verbatim: "\(state.topology?.nodes.count ?? 0)").foregroundStyle(.secondary).monospacedDigit()
            }
            Button {
                Task { if let client = cluster.client { await state.load(client) } }
            } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help("Read again")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: The graph

    /// Where each card's top left corner is.
    private func positions(_ topology: KubeTopology) -> [String: CGPoint] {
        var points: [String: CGPoint] = [:]
        for (column, nodes) in topology.columns.enumerated() {
            for (row, node) in nodes.enumerated() {
                points[node.id] = CGPoint(x: Self.margin + CGFloat(column) * (Self.cardWidth + Self.columnGap),
                                          y: Self.margin + Self.headerHeight + CGFloat(row) * (Self.cardHeight + Self.rowGap))
            }
        }
        return points
    }

    private func graph(_ topology: KubeTopology) -> some View {
        let points = positions(topology)
        let lit = state.hovered.map { topology.connected(to: $0) }
        let tallest = topology.columns.map(\.count).max() ?? 0
        let width = Self.margin * 2 + CGFloat(topology.columns.count) * Self.cardWidth + CGFloat(topology.columns.count - 1) * Self.columnGap
        let height = Self.margin * 2 + Self.headerHeight + CGFloat(tallest) * (Self.cardHeight + Self.rowGap)
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for edge in topology.edges {
                        guard let from = points[edge.from], let to = points[edge.to] else { continue }
                        let start = CGPoint(x: from.x + Self.cardWidth, y: from.y + Self.cardHeight / 2)
                        let end = CGPoint(x: to.x, y: to.y + Self.cardHeight / 2)
                        var path = Path()
                        path.move(to: start)
                        path.addCurve(to: end, control1: CGPoint(x: start.x + Self.columnGap / 2, y: start.y),
                                      control2: CGPoint(x: end.x - Self.columnGap / 2, y: end.y))
                        let on = lit.map { $0.contains(edge.from) && $0.contains(edge.to) }
                        context.stroke(path, with: .color(on == true ? StudioColor.accent : Color.secondary.opacity(on == false ? 0.08 : 0.3)),
                                       lineWidth: on == true ? 1.6 : 1)
                    }
                }
                .frame(width: width, height: height)
                .allowsHitTesting(false)
                ForEach(Array(KubeTopology.columns.enumerated()), id: \.offset) { column, title in
                    HStack(spacing: 4) {
                        Text(LocalizedStringKey(title)).font(.caption.weight(.semibold))
                        Text(verbatim: "\(topology.columns[column].count)").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: Self.cardWidth, alignment: .leading)
                    .offset(x: Self.margin + CGFloat(column) * (Self.cardWidth + Self.columnGap), y: Self.margin)
                }
                ForEach(topology.nodes) { node in
                    if let point = points[node.id] {
                        card(node, dimmed: lit.map { !$0.contains(node.id) } ?? false, lit: state.hovered == node.id || state.focus == node.id)
                            .offset(x: point.x, y: point.y)
                    }
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
    }

    private func card(_ node: KubeTopology.Node, dimmed: Bool, lit: Bool) -> some View {
        let kind = cluster.kind(node.kind)
        let tone = KubeStyle.color(node.tone)
        return HStack(spacing: 8) {
            Image(systemName: kind?.symbol ?? (node.kind == "replicasets" ? "square.on.square" : "cube"))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: node.name).font(.callout).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    Circle().fill(tone).frame(width: 6, height: 6)
                    Text(verbatim: node.status).font(.caption).foregroundStyle(node.tone == .muted ? .secondary : tone).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(width: Self.cardWidth, height: Self.cardHeight)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(lit ? StudioColor.accent : StudioColor.hairline, lineWidth: lit ? 1.5 : 1))
        .opacity(dimmed ? 0.35 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onHover { inside in
            if inside { state.hovered = node.id } else if state.hovered == node.id { state.hovered = nil }
        }
        .onTapGesture {
            guard kind != nil else { return }
            open(KubeLink(kind: node.kind, name: node.name, namespace: state.namespace))
        }
        .contextMenu {
            Button("Focus on dependencies") { focus(node.id) }
            if state.focus != nil { Button("Show all resources") { focus(nil) } }
        }
        .help(kind == nil ? "\(node.name)" : String(localized: "Open \(node.name) in its list"))
    }
}
