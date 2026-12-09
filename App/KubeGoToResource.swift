import Kube
import StudioArt
import SwiftUI

/// ⇧⌘O on the Kubernetes page: an object of the cluster by a few letters of its name, kind or namespace, as the
/// kuberneties extension's Go to Resource finds it. Names come as metadata alone, the kinds read side by side.
struct KubeGoToResource: View {
    let cluster: KubeCluster
    let open: (KubeObjectName) -> Void
    let close: () -> Void

    /// The kinds searched, as the extension searches them; Helm releases from their Secrets' labels.
    static let kinds: [KubeKind] = [.pods, .deployments, .statefulSets, .daemonSets, .cronJobs, .jobs, .services, .ingresses,
                                    .configMaps, .secrets, .volumeClaims, .nodes, .namespaces]

    @State private var query = ""
    @State private var objects: [KubeObjectName] = []
    @State private var highlighted = 0
    @State private var reading = true
    @FocusState private var focused: Bool

    private var found: [KubeObjectName] {
        Array(KubeSearch.matches(objects, query: query, title: Self.title).prefix(80))
    }

    var body: some View {
        let found = found
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Go to Resource", text: $query, prompt: Text("Name, kind or namespace in \(cluster.context.name)"))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { run(found) }
                    .onKeyPress(.downArrow) { move(1, in: found); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: found); return .handled }
                    .onKeyPress(.return) { run(found); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if reading { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element) { position, object in
                            row(object, highlighted: position == highlighted)
                                .contentShape(Rectangle())
                                .onTapGesture { highlighted = position; run(found) }
                                .id(position)
                        }
                    }
                    .padding(8)
                }
                .overlay {
                    if found.isEmpty {
                        Group {
                            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                                Text("\(objects.count) objects")
                            } else if reading && objects.isEmpty {
                                Text("Reading the cluster…")
                            } else {
                                Text("Nothing matches")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
        }
        .frame(width: 680, height: 460)
        .onChange(of: query) { highlighted = 0 }
        .onAppear {
            focused = true
            #if DEBUG
            if let query = UserDefaults.standard.string(forKey: "StudioKubeGoTo") { self.query = query }
            #endif
        }
        .task { await read() }
    }

    static func title(_ kind: String) -> String {
        kind == KubeSelection.helm ? "Helm" : kinds.first { $0.id == kind }?.title ?? kind
    }

    private func row(_ object: KubeObjectName, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: object.kind == KubeSelection.helm ? "helm" : Self.kinds.first { $0.id == object.kind }?.symbol ?? "cube")
                .frame(width: 18)
                .foregroundStyle(highlighted ? .white : .secondary)
            Text(verbatim: object.name).lineLimit(1)
            if let namespace = object.namespace {
                Text(verbatim: namespace)
                    .font(.caption)
                    .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(verbatim: Self.title(object.kind))
                .font(.caption)
                .foregroundStyle(highlighted ? .white : StudioColor.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(highlighted ? Color.white.opacity(0.2) : StudioColor.accent.opacity(0.12)))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(highlighted ? .white : .primary)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    /// Every kind in every namespace the page may see, side by side; a kind the user may not list is left out.
    private func read() async {
        guard let client = cluster.client else { reading = false; return }
        let namespaces: [String?] = !cluster.namespace.isEmpty ? [cluster.namespace]
            : cluster.namespaceFilter.isEmpty ? [nil] : cluster.namespaceFilter.map { $0 }
        await withTaskGroup(of: [KubeObjectName].self) { group in
            for kind in Self.kinds {
                for namespace in kind.namespaced ? namespaces : [nil] {
                    group.addTask { (try? await client.names(kind, namespace: namespace)) ?? [] }
                }
            }
            for namespace in namespaces {
                group.addTask { (try? await client.helmNames(namespace: namespace)) ?? [] }
            }
            for await names in group where !Task.isCancelled { objects += names }
        }
        reading = false
    }

    private func move(_ step: Int, in found: [KubeObjectName]) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func run(_ found: [KubeObjectName]) {
        guard found.indices.contains(highlighted) else { return }
        let object = found[highlighted]
        close()
        open(object)
    }
}

extension KubeCluster: Identifiable {}
