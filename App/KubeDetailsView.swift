import Kube
import StudioArt
import SwiftUI

/// The picked object's details, as OpenLens lays them out: a card per section — its fields, a pod's containers,
/// conditions, labels and annotations as chips. Links go to the objects they name.
struct KubeDetailsView: View {
    let kind: KubeKind
    let row: KubeRow
    let client: KubeClient
    let open: (KubeLink) -> Void
    /// A workload's or a node's pods, read when it's picked.
    @State private var pods: [KubeRow]?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(kind.details(of: row.object)) { section in
                    switch section {
                    case .fields(let title, let fields):
                        KubeCard(title: LocalizedStringKey(title)) {
                            KubeFieldList(fields: fields, open: open)
                        }
                    case .containers(let containers):
                        KubeCard(title: "Containers") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(containers) { container in
                                    KubeContainerView(container: container)
                                    if container.id != containers.last?.id { Divider() }
                                }
                            }
                        }
                    case .conditions(let conditions):
                        KubeCard(title: "Conditions") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(conditions) { condition in
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        let good = condition.status == "True"
                                        Text(verbatim: condition.type)
                                            .font(.system(size: 11, weight: .medium))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .foregroundStyle(good ? StudioColor.success : .secondary)
                                            .background((good ? StudioColor.success : Color.secondary).opacity(0.15), in: Capsule())
                                        Text(verbatim: [condition.reason, condition.message].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 0)
                                        Text(verbatim: condition.age).foregroundStyle(.tertiary).monospacedDigit()
                                    }
                                }
                            }
                        }
                    case .labels(let title, let labels):
                        KubeCard(title: LocalizedStringKey(title)) {
                            KubeChips(items: labels.map { "\($0.key)=\($0.value)" })
                        }
                    }
                    if case .fields(let title, _) = section, title == "Spec" || title == "Node" || title == "Connection", let pods {
                        KubeCard(title: "Pods (\(pods.count))") {
                            if pods.isEmpty {
                                Text("None").foregroundStyle(.secondary)
                            } else {
                                KubePodList(pods: pods, open: open)
                            }
                        }
                    }
                }
            }
            .font(.system(size: 12))
            .padding(14)
        }
        .task(id: row.id) { await loadPods() }
    }

    /// The pods a workload or service selects, or a node runs, with what they use.
    private func loadPods() async {
        pods = nil
        var query: [String: String] = [:]
        let namespace = row.namespace
        switch kind.id {
        case "deployments", "statefulsets", "daemonsets", "jobs":
            let labels = (row.object.at("spec", "selector", "matchLabels")?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }
            guard !labels.isEmpty else { return }
            query["labelSelector"] = labels.joined(separator: ",")
        case "services":
            let labels = (row.object.at("spec", "selector")?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }
            guard !labels.isEmpty else { return }
            query["labelSelector"] = labels.joined(separator: ",")
        case "nodes":
            query["fieldSelector"] = "spec.nodeName=\(row.name)"
        default:
            return
        }
        query["limit"] = "200"
        guard let list = try? await client.get(KubeKind.pods.path(namespace: kind == .nodes ? nil : namespace), query: query) else { return }
        let usage = await client.usage(.pods, namespace: kind == .nodes ? nil : namespace)
        guard !Task.isCancelled else { return }
        pods = KubeKind.pods.rows(of: list, usage: KubeUsageContext(pods: usage))
    }
}

/// A short list of pods inside a card: status, name, CPU, memory, restarts; a click opens the pod.
private struct KubePodList: View {
    let pods: [KubeRow]
    let open: (KubeLink) -> Void

    var body: some View {
        let columns = KubeKind.pods.columns
        let index = { (id: String) in columns.firstIndex { $0.id == id } ?? 0 }
        VStack(spacing: 0) {
            ForEach(pods) { pod in
                Button {
                    open(KubeLink(kind: "pods", name: pod.name, namespace: pod.namespace))
                } label: {
                    HStack(spacing: 10) {
                        Circle().fill(KubeStyle.color(pod.tone)).frame(width: 7, height: 7)
                        Text(verbatim: pod.name).foregroundStyle(StudioColor.accent).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        ForEach(["cpu", "memory"], id: \.self) { id in
                            let cell = pod.cells[index(id)]
                            Text(verbatim: cell.text)
                                .foregroundStyle(cell.tone == .plain ? AnyShapeStyle(.secondary) : AnyShapeStyle(KubeStyle.color(cell.tone)))
                                .monospacedDigit()
                                .frame(width: 92, alignment: .trailing)
                        }
                        Text(verbatim: pod.cells[index("status")].text)
                            .foregroundStyle(KubeStyle.color(pod.cells[index("status")].tone))
                            .frame(width: 110, alignment: .trailing)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A section's card: its title in small capitals, its content on the pane's colour.
struct KubeCard<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(.secondary)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(StudioColor.pane, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(StudioColor.hairline, lineWidth: 0.5))
        }
    }
}

/// Keys on the left in a column of their own, values beside them; a value that names an object is a link.
struct KubeFieldList: View {
    let fields: [KubeField]
    let open: (KubeLink) -> Void

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(fields) { field in
                GridRow {
                    Text(LocalizedStringKey(field.key))
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.leading)
                    if let link = field.link {
                        Button { open(link) } label: {
                            Text(verbatim: field.value).foregroundStyle(StudioColor.accent).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(verbatim: field.value)
                            .foregroundStyle(field.tone == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(field.tone)))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// Labels and annotations as chips that wrap.
struct KubeChips: View {
    let items: [String]

    var body: some View {
        KubeFlow(spacing: 5) {
            ForEach(items, id: \.self) { item in
                Text(verbatim: item)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    .help(Text(verbatim: item))
                    .textSelection(.enabled)
            }
        }
    }
}

/// Lays its children out in rows, wrapping when the width runs out.
struct KubeFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        let rows = arrange(subviews, width: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            for (index, x) in row.items {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + row.y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            }
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [(y: CGFloat, height: CGFloat, items: [(Int, CGFloat)])] {
        var rows: [(y: CGFloat, height: CGFloat, items: [(Int, CGFloat)])] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var height: CGFloat = 0
        var items: [(Int, CGFloat)] = []
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let itemWidth = min(size.width, width)
            if x > 0, x + itemWidth > width {
                rows.append((y, height, items))
                y += height + spacing
                x = 0
                height = 0
                items = []
            }
            items.append((index, x))
            x += itemWidth + spacing
            height = max(height, size.height)
        }
        if !items.isEmpty { rows.append((y, height, items)) }
        return rows
    }
}

/// One container: its state, image, ports, resources, what it runs, its mounts and environment.
private struct KubeContainerView: View {
    let container: KubeContainer
    @State private var showsEnvironment = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(KubeStyle.color(container.tone)).frame(width: 10, height: 10)
                Text(verbatim: container.name).font(.system(size: 12.5, weight: .semibold))
                if container.initial {
                    Text("init").font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).background(.quaternary, in: Capsule())
                }
                Text(verbatim: container.state).foregroundStyle(KubeStyle.color(container.tone))
                Spacer()
                if container.restarts > 0 {
                    Text("\(container.restarts) restarts").foregroundStyle(.orange).monospacedDigit()
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                row("Image", container.image)
                if !container.ports.isEmpty { row("Ports", container.ports.joined(separator: ", ")) }
                row("Requests", container.requests)
                row("Limits", container.limits)
                if let command = container.command { row("Command", command) }
                if let last = container.lastState { row("Last State", last, tone: .warning) }
                if !container.mounts.isEmpty { row("Mounts", container.mounts.joined(separator: "\n")) }
            }
            if !container.env.isEmpty {
                DisclosureGroup(isExpanded: $showsEnvironment) {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 3) {
                        ForEach(Array(container.env.enumerated()), id: \.offset) { _, variable in
                            GridRow {
                                Text(verbatim: variable.name).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                Text(verbatim: variable.value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Environment (\(container.env.count))").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ key: LocalizedStringKey, _ value: String, tone: KubeTone = .plain) -> some View {
        GridRow {
            Text(key).foregroundStyle(.secondary)
            Text(verbatim: value)
                .foregroundStyle(tone == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(tone)))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A container's log: the time in a dim column of its own, lines that report errors or warnings tinted, a filter
/// that keeps only the lines with its words; it opens at the end, where the newest lines are.
struct KubeLogView: View {
    struct Line: Identifiable {
        let id: Int
        let time: String
        let text: String
        let tone: KubeTone
    }

    let text: String
    let filter: String

    private var lines: [Line] {
        let words = filter.lowercased().split(separator: " ")
        var lines: [Line] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !raw.isEmpty {
            // `timestamps=true` puts the RFC 3339 time first; it's shown to the second.
            var time = ""
            var body = Substring(raw)
            if let space = raw.firstIndex(of: " "), raw.first?.isNumber == true, raw.distance(from: raw.startIndex, to: space) >= 20 {
                let stamp = raw[..<space]
                time = String(stamp.dropFirst(11).prefix(8))
                body = raw[raw.index(after: space)...]
            }
            let lower = body.lowercased()
            if !words.isEmpty, !words.allSatisfy({ lower.contains($0) }) { continue }
            let tone: KubeTone = lower.contains("error") || lower.contains("fatal") || lower.contains("panic") || lower.contains("exception") ? .failure
                : lower.contains("warn") ? .warning : .plain
            lines.append(Line(id: index, time: time, text: String(body), tone: tone))
        }
        return lines
    }

    var body: some View {
        let lines = lines
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: line.time).foregroundStyle(.tertiary).lineLimit(1).fixedSize().frame(width: 58, alignment: .leading)
                            Text(verbatim: line.text)
                                .foregroundStyle(line.tone == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(line.tone)))
                                .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1)
                        .background(line.tone == .failure ? StudioColor.failure.opacity(0.08) : line.tone == .warning ? Color.orange.opacity(0.06) : .clear)
                        .id(line.id)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(.vertical, 6)
            }
            .onAppear { if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            .onChange(of: text) { if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
    }
}
