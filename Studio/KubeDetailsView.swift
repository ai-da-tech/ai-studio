import AppKit
import Kube
import StudioArt
import SwiftUI

/// The picked object's details as a grouped form, the way macOS settings lay things out: a section per part — its
/// fields, each container, conditions, labels and annotations; values that name an object are links.
struct KubeDetailsView: View {
    let kind: KubeKind
    let row: KubeRow
    let client: KubeClient
    let open: (KubeLink) -> Void
    /// Whether the page may change the cluster, and how it reads the list again after a change.
    var allowsChanges = false
    var reload: (() async -> Void)?
    /// A workload's or a node's pods, read when it's picked.
    @State private var pods: [KubeRow]?

    private var externalSecret: KubeExternalSecret? {
        kind.id == KubeExternalSecret.kindID ? KubeExternalSecret(row.object) : nil
    }

    var body: some View {
        Form {
            ForEach(kind.details(of: row.object)) { section in
                switch section {
                case .fields("Remote Keys", _) where externalSecret != nil:
                    // The ExternalSecret's section below shows them, as Vault paths when the store is a Vault.
                    EmptyView()
                case .fields(let title, let fields):
                    Section(LocalizedStringKey(title)) {
                        ForEach(fields) { KubeFieldRow(field: $0, open: open) }
                    }
                    if title == "Sync", let externalSecret {
                        KubeExternalSecretSection(secret: externalSecret, client: client, allowsChanges: allowsChanges, reload: reload)
                    }
                case .secret(let keys):
                    KubeSecretSection(keys: keys, name: row.name, namespace: row.namespace ?? "", client: client)
                case .containers(let containers):
                    ForEach(containers) { KubeContainerSection(container: $0) }
                case .conditions(let conditions):
                    Section("Conditions") {
                        ForEach(conditions) { condition in
                            LabeledContent {
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(verbatim: condition.age).monospacedDigit()
                                    let note = [condition.reason, condition.message].filter { !$0.isEmpty }.joined(separator: " · ")
                                    if !note.isEmpty {
                                        Text(verbatim: note).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing).textSelection(.enabled)
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle().fill(condition.status == "True" ? StudioColor.success : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                                    Text(verbatim: condition.type)
                                }
                            }
                        }
                    }
                case .labels(let title, let labels):
                    Section(LocalizedStringKey(title)) {
                        ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                            LabeledContent {
                                Text(verbatim: label.value).textSelection(.enabled).multilineTextAlignment(.trailing).lineLimit(4)
                            } label: {
                                Text(verbatim: label.key).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                if case .fields(let title, _) = section, title == "Spec" || title == "Node" || title == "Connection", let pods {
                    Section("Pods (\(pods.count))") {
                        if pods.isEmpty {
                            Text("None").foregroundStyle(.secondary)
                        } else {
                            ForEach(pods) { KubePodRow(pod: $0, open: open) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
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

/// A Secret's keys: each value hidden until its eye is pressed (or Show All), then read from the cluster and shown
/// decoded in full, in a fixed-width face, wrapped; the copy button copies it decoded. Nothing is kept once the
/// page moves on.
private struct KubeSecretSection: View {
    let keys: [String]
    let name: String
    let namespace: String
    let client: KubeClient
    @State private var shown: Set<String> = []
    @State private var values: [String: KubeSecretValue]?
    @State private var problem: String?

    var body: some View {
        Section {
            if keys.isEmpty {
                Text("No keys").foregroundStyle(.secondary)
            }
            if let problem {
                Text(verbatim: problem).font(.callout).foregroundStyle(StudioColor.failure).textSelection(.enabled)
            }
            ForEach(keys, id: \.self) { key in
                let open = shown.contains(key)
                let value = values?[key]
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(verbatim: key).font(.system(.body, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if open, let value {
                            Text(verbatim: value.data.count == 1 ? "1 byte" : "\(value.data.count) bytes").font(.caption).foregroundStyle(.tertiary)
                        }
                        Button {
                            Task { await toggle([key]) }
                        } label: {
                            Image(systemName: open ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(open ? "Hide the Value" : "Show the Value")
                        .accessibilityLabel(open ? "Hide the Value" : "Show the Value")
                        Button {
                            Task {
                                guard let value = await read()?[key] else { return }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(value.text ?? value.data.base64EncodedString(), forType: .string)
                            }
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy the Value")
                        .accessibilityLabel("Copy the Value")
                    }
                    if open, let value {
                        Text(verbatim: value.text ?? value.data.base64EncodedString())
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(value.text == nil ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(StudioColor.track.opacity(0.5)))
                        if value.text == nil {
                            Text("Binary; shown as Base64.").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(verbatim: "••••••••").foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack {
                Text("Data")
                Spacer()
                if !keys.isEmpty {
                    Button(shown.count == keys.count ? "Hide All" : "Show All") {
                        Task { await toggle(shown.count == keys.count ? keys : keys.filter { !shown.contains($0) }) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        }
        .onChange(of: name) {
            shown = []
            values = nil
            problem = nil
        }
        .onDisappear { values = nil }
    }

    private func toggle(_ toggled: [String]) async {
        if toggled.allSatisfy(shown.contains) {
            shown.subtract(toggled)
            if shown.isEmpty { values = nil }
            return
        }
        guard await read() != nil else { return }
        shown.formUnion(toggled)
    }

    /// The values, read once while they're shown.
    private func read() async -> [String: KubeSecretValue]? {
        if let values { return values }
        do {
            let read = try await client.secretValues(name, namespace: namespace)
            values = read
            problem = nil
            return read
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }
}

/// A field: its key on the left, the value on the right; a value that names an object opens it.
private struct KubeFieldRow: View {
    let field: KubeField
    let open: (KubeLink) -> Void

    var body: some View {
        LabeledContent(LocalizedStringKey(field.key)) {
            if let link = field.link {
                Button { open(link) } label: {
                    Text(verbatim: field.value).foregroundStyle(StudioColor.accent).multilineTextAlignment(.trailing)
                }
                .buttonStyle(.plain)
            } else {
                Text(verbatim: field.value)
                    .foregroundStyle(field.tone == .plain ? AnyShapeStyle(.secondary) : AnyShapeStyle(KubeStyle.color(field.tone)))
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
    }
}

/// A pod in a workload's section: its state, name, CPU and memory, status; a click opens it.
private struct KubePodRow: View {
    let pod: KubeRow
    let open: (KubeLink) -> Void

    var body: some View {
        let columns = KubeKind.pods.columns
        let cell = { (id: String) in pod.cells[columns.firstIndex { $0.id == id } ?? 0] }
        Button {
            open(KubeLink(kind: "pods", name: pod.name, namespace: pod.namespace))
        } label: {
            LabeledContent {
                HStack(spacing: 14) {
                    Text(verbatim: cell("cpu").text).monospacedDigit()
                    Text(verbatim: cell("memory").text).monospacedDigit()
                    Text(verbatim: cell("status").text)
                        .foregroundStyle(cell("status").tone == .ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(KubeStyle.color(cell("status").tone)))
                        .frame(minWidth: 70, alignment: .trailing)
                }
                .foregroundStyle(.secondary)
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(KubeStyle.color(pod.tone)).frame(width: 7, height: 7)
                    Text(verbatim: pod.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One container as a section: its state in the header, then image, ports, resources, command, mounts, environment.
private struct KubeContainerSection: View {
    let container: KubeContainer

    var body: some View {
        Section {
            row("Image", container.image)
            if !container.ports.isEmpty { row("Ports", container.ports.joined(separator: ", ")) }
            row("Requests", container.requests)
            row("Limits", container.limits)
            if container.restarts > 0 { row("Restarts", "\(container.restarts)", tone: .warning) }
            if let command = container.command { row("Command", command) }
            if let last = container.lastState { row("Last State", last, tone: .warning) }
            if !container.mounts.isEmpty { row("Mounts", container.mounts.joined(separator: "\n")) }
            if !container.env.isEmpty {
                DisclosureGroup {
                    ForEach(Array(container.env.enumerated()), id: \.offset) { _, variable in
                        LabeledContent {
                            Text(verbatim: variable.value).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing).textSelection(.enabled)
                        } label: {
                            Text(verbatim: variable.name).font(.system(.body, design: .monospaced))
                        }
                    }
                } label: {
                    Text("Environment (\(container.env.count))")
                }
            }
        } header: {
            HStack(spacing: 6) {
                Circle().fill(KubeStyle.color(container.tone)).frame(width: 7, height: 7)
                Text(verbatim: container.name)
                if container.initial { Text("init").foregroundStyle(.secondary) }
                Spacer()
                Text(verbatim: container.state).foregroundStyle(container.tone == .ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(KubeStyle.color(container.tone)))
            }
        }
    }

    private func row(_ key: LocalizedStringKey, _ value: String, tone: KubeTone = .plain) -> some View {
        LabeledContent(key) {
            Text(verbatim: value)
                .foregroundStyle(tone == .plain ? AnyShapeStyle(.secondary) : AnyShapeStyle(KubeStyle.color(tone)))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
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
