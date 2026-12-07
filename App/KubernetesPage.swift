import AppKit
import Databases
import Kube
import Observation
import StudioArt
import SwiftUI
import Terminals

/// What the Kubernetes page shows: a kind of object in one cluster.
struct KubeSelection: Hashable {
    let context: String
    let kind: String

    /// The kind a cluster's Overview page goes by.
    static let overview = "overview"
}

/// The project's clusters: the contexts its Kubernetes MCP servers allow, read straight from their API servers.
@MainActor
@Observable
final class ProjectKubernetes {
    var selection: KubeSelection?
    private(set) var clusters: [KubeCluster] = []
    private(set) var error: String?
    private(set) var isLoading = false
    private var targets: [ProjectMCP.KubeTarget]?

    /// Reads the kubeconfigs again when the servers change; clusters already open stay.
    func sync(_ targets: [ProjectMCP.KubeTarget]) async {
        guard targets != self.targets else { return }
        self.targets = targets
        isLoading = true
        defer { isLoading = false }
        var found: [KubeCluster] = []
        error = nil
        for target in targets {
            do {
                let (contexts, _) = try await KubeConfig.load(path: target.kubeconfig)
                let chosen = target.contexts.isEmpty ? contexts.filter { !$0.looksLikeProduction } : target.contexts.compactMap { name in contexts.first { $0.name == name } }
                for context in chosen where !found.contains(where: { $0.context.name == context.name }) {
                    let kept = clusters.first { $0.context == context && $0.namespaceFilter == target.namespaces && $0.allowsChanges == target.allowsChanges }
                    found.append(kept ?? KubeCluster(context, namespaces: target.namespaces, allowsChanges: target.allowsChanges))
                }
                let missing = target.contexts.filter { name in !contexts.contains { $0.name == name } }
                if !missing.isEmpty { error = String(localized: "Not in the kubeconfig: \(missing.joined(separator: ", "))") }
            } catch {
                self.error = error.localizedDescription
            }
        }
        for cluster in clusters where !found.contains(where: { $0 === cluster }) { cluster.close() }
        clusters = found
        for cluster in found where cluster.client == nil { Task { await cluster.connect() } }
        if selection == nil || !found.contains(where: { $0.context.name == selection?.context }) {
            #if DEBUG
            // `-StudioKube context/kind` opens that list, for screenshots.
            if let wanted = UserDefaults.standard.string(forKey: "StudioKube")?.split(separator: "/"), wanted.count == 2 {
                selection = KubeSelection(context: String(wanted[0]), kind: String(wanted[1]))
                return
            }
            #endif
            selection = found.first { !$0.context.looksLikeProduction }.map { KubeSelection(context: $0.context.name, kind: KubeSelection.overview) }
        }
    }

    func cluster(_ name: String) -> KubeCluster? { clusters.first { $0.context.name == name } }

    /// Goes to the object a link names: its kind's list in the same cluster, with it picked.
    func open(_ link: KubeLink, in context: String) {
        guard let cluster = cluster(context), let kind = KubeKind.all.first(where: { $0.id == link.kind }) else { return }
        selection = KubeSelection(context: context, kind: kind.id)
        guard !link.name.isEmpty else { return }
        let list = cluster.list(kind)
        list.search = ""
        list.pending = link
        if let row = list.rows.first(where: { $0.name == link.name && (link.namespace == nil || $0.namespace == link.namespace) }) {
            list.picked = row.id
            list.pending = nil
        }
        selection = KubeSelection(context: context, kind: kind.id)
    }
}

/// One cluster: its client, its namespaces and the lists the user has opened.
@MainActor
@Observable
final class KubeCluster {
    enum State { case connecting, connected(String), failed(String) }

    let context: KubeContext
    /// The namespaces the project's server limits it to; any when empty.
    let namespaceFilter: [String]
    /// Whether its server allows scale, restart and pod delete (`READ_ONLY_MODE=false`); the page follows it.
    let allowsChanges: Bool
    private(set) var state = State.connecting
    private(set) var client: KubeClient?
    private(set) var namespaces: [String] = []
    /// The namespace shown; all of them (or of the filter) when empty.
    var namespace = ""
    private var lists: [String: KubeListState] = [:]
    /// The cluster's overview page, kept with its usage history while the cluster is open.
    let overview = KubeOverviewState()
    /// Ports of this cluster's pods on this Mac.
    private(set) var forwards: [KubeForward] = []

    func forward(pod: String, namespace: String, port: Int, localPort: UInt16) async throws {
        guard let client else { return }
        let forward = try KubePortForward(client: client, pod: pod, namespace: namespace, remotePort: port, localPort: localPort)
        _ = try await forward.start()
        forwards.append(KubeForward(forward: forward, context: context.name))
    }

    func stop(_ item: KubeForward) {
        item.forward.stop()
        forwards.removeAll { $0.id == item.id }
    }

    init(_ context: KubeContext, namespaces: [String], allowsChanges: Bool) {
        self.context = context
        namespaceFilter = namespaces
        self.allowsChanges = allowsChanges
        namespace = namespaces.count == 1 ? namespaces[0] : ""
        #if DEBUG
        // `-StudioKubeNamespace name` opens the cluster in that namespace, for screenshots.
        if let wanted = UserDefaults.standard.string(forKey: "StudioKubeNamespace") { namespace = wanted }
        #endif
    }

    func connect() async {
        state = .connecting
        do {
            let client = try KubeClient(context)
            let version = try await client.version()
            self.client = client
            state = .connected(version)
            if namespaceFilter.isEmpty {
                namespaces = (try? await KubeKind.namespaces.rows(of: client.get(KubeKind.namespaces.path(namespace: nil))).map(\.name)) ?? []
            } else {
                namespaces = namespaceFilter
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func reconnect() async {
        close()
        client = nil
        await connect()
    }

    /// Stops this cluster's forwards and ends its shells: before connecting again, or when it's let go.
    func close() {
        for item in forwards { item.forward.stop() }
        forwards = []
        for list in lists.values { list.closeShells() }
        lists = [:]
    }

    isolated deinit {
        close()
    }

    func list(_ kind: KubeKind) -> KubeListState {
        if let list = lists[kind.id] { return list }
        let list = KubeListState(kind: kind)
        lists[kind.id] = list
        return list
    }
}

/// A list of one kind as the user left it: the rows, the filter, the picked object and what's read of it.
@MainActor
@Observable
final class KubeListState {
    enum Tab: String { case details, object, logs, shell, events }

    let kind: KubeKind
    /// The objects read, as the API server gave them; the rows are built from them and what they use.
    private var objects: [JSONNode] = []
    private var usage = KubeUsageContext()
    private(set) var rows: [KubeRow] = []
    private(set) var error: String?
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    /// How many objects are read: a page at first, more on Load more; a cluster may hold thousands of pods.
    private(set) var wanted = KubeListState.page
    /// Objects the API server has beyond those read, when it says; nil when it doesn't, 0 when none.
    private(set) var remaining: Int?
    private(set) var hasMore = false
    var namespaceRead: String?
    static let page = 200
    var search = ""
    /// The column the table is sorted by, and which way; the API server's order when nil.
    var sort: (column: String, ascending: Bool)?
    var picked: String?
    /// An object a link led to, picked once its list is read.
    var pending: KubeLink?
    var tab = Tab.details
    var container = ""
    private(set) var logs: String?
    private(set) var logsError: String?
    private(set) var events: [KubeRow]?
    /// Shells opened in pods, by the pod's row; they stay while the user looks elsewhere.
    var shells: [String: KubeShell] = [:]

    func closeShells() {
        for shell in shells.values { shell.close() }
        shells = [:]
    }

    init(kind: KubeKind) {
        self.kind = kind
    }

    var columns: [KubeColumn] { kind.columns }

    var shown: [KubeRow] {
        let words = search.lowercased().split(separator: " ")
        var shown = words.isEmpty ? rows : rows.filter { row in words.allSatisfy { row.searchText.contains($0) } }
        if let sort, let index = columns.firstIndex(where: { $0.id == sort.column }) {
            shown.sort { a, b in
                let x = a.cells[index].sort, y = b.cells[index].sort
                return sort.ascending ? x < y : y < x
            }
        }
        return shown
    }

    var pickedRow: KubeRow? { rows.first { $0.id == picked } }

    /// Reads the next page too.
    func more(_ client: KubeClient, namespace: String, filter: [String]) async {
        wanted += Self.page
        await load(client, namespace: namespace, filter: filter)
    }

    /// Back to the first page, when the namespace changes.
    func reset() {
        wanted = Self.page
    }

    /// The list in `namespace`, or in each of `filter` when the server limits it and no one namespace is chosen.
    func load(_ client: KubeClient, namespace: String, filter: [String]) async {
        isLoading = true
        defer { isLoading = false }
        let kind = kind
        do {
            var found: [JSONNode] = []
            var more = false
            var beyond: Int? = 0
            // The API server hands lists out in pages (`limit`, then `continue`); only the first `wanted` are read.
            func read(_ namespace: String?) async throws {
                let list = try await client.get(kind.path(namespace: namespace), query: ["limit": "\(wanted)"])
                found += list["items"]?.items ?? []
                let token = list.at("metadata", "continue")?.string ?? ""
                if !token.isEmpty {
                    more = true
                    let left = list.at("metadata", "remainingItemCount")?.int
                    beyond = left.flatMap { left in beyond.map { $0 + left } }
                }
            }
            if kind.namespaced, namespace.isEmpty, !filter.isEmpty {
                for name in filter { try await read(name) }
            } else {
                try await read(kind.namespaced ? namespace : nil)
            }
            // An object a link led to that isn't among the first read is read by itself.
            if let pending, pending.kind == kind.id,
               !found.contains(where: { $0.at("metadata", "name")?.string == pending.name && $0.at("metadata", "namespace")?.string == pending.namespace }),
               let object = try? await client.get(kind.path(of: pending.name, namespace: pending.namespace)) {
                found.insert(object, at: 0)
            }
            hasMore = more
            remaining = beyond
            objects = found
            // The rows show at once with what they used last time; fresh usage follows.
            rows = kind.rows(objects, usage: usage)
            error = nil
            loadedAt = .now
            pickPending()
            if kind.hasUsage {
                var fresh: [String: KubeUsage]?
                if kind.namespaced, namespace.isEmpty, !filter.isEmpty {
                    for name in filter { if let part = await client.usage(kind, namespace: name) { fresh = (fresh ?? [:]).merging(part) { $1 } } }
                } else {
                    fresh = await client.usage(kind, namespace: kind.namespaced && !namespace.isEmpty ? namespace : nil)
                }
                guard !Task.isCancelled else { return }
                if kind == .pods { usage.pods = fresh } else { usage.nodes = fresh }
                rows = kind.rows(objects, usage: usage)
            }
        } catch let failure as KubeClient.Failure where failure.isForbidden && namespace.isEmpty && kind.namespaced {
            error = String(localized: "This user can't list \(kind.title) in every namespace; choose a namespace above.")
            rows = []
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }

    private func pickPending() {
        guard let pending, pending.kind == kind.id else { return }
        if let row = rows.first(where: { $0.name == pending.name && (pending.namespace == nil || $0.namespace == pending.namespace) }) {
            picked = row.id
            tab = .details
        }
        self.pending = nil
    }

    func loadLogs(_ client: KubeClient) async {
        guard let row = pickedRow else { return }
        let containers = Self.containers(of: row)
        if !containers.contains(container) {
            // The container kubectl logs would pick: the pod's default, else its first main one.
            let preferred = row.object.at("metadata", "annotations", "kubectl.kubernetes.io/default-container")?.string
            let main = (row.object.at("spec", "containers")?.items ?? []).compactMap { $0["name"]?.string }
            container = preferred.flatMap { containers.contains($0) ? $0 : nil } ?? main.first ?? containers.first ?? ""
        }
        logs = nil
        logsError = nil
        do {
            logs = try await client.text(KubeKind.pods.path(of: row.name, namespace: row.namespace) + "/log",
                                         query: ["container": container, "tailLines": "1000", "timestamps": "true"])
        } catch {
            // A read the page let go of (another container, another pod) isn't a failure to show.
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled { return }
            logsError = error.localizedDescription
        }
    }

    func loadEvents(_ client: KubeClient) async {
        guard let row = pickedRow else { return }
        events = nil
        var selector = "involvedObject.name=\(row.name)"
        if let uid = row.object.at("metadata", "uid")?.string { selector += ",involvedObject.uid=\(uid)" }
        let path = KubeKind.events.path(namespace: row.namespace ?? "")
        let list = try? await client.get(path, query: ["fieldSelector": selector])
        events = list.map { KubeKind.events.rows(of: $0) } ?? []
    }

    static func containers(of pod: KubeRow) -> [String] {
        let spec = pod.object["spec"]
        return ((spec?["initContainers"]?.items ?? []) + (spec?["containers"]?.items ?? [])).compactMap { $0["name"]?.string }
    }

    func forgetPicked() {
        logs = nil
        logsError = nil
        events = nil
    }
}

// MARK: Page

/// The project's Kubernetes page, as OpenLens has it: clusters and kinds on the left, the kind's objects in the
/// middle, the picked one on the right — its object, a pod's logs, its events. What changes the cluster asks first.
struct KubernetesPage: View {
    let model: ProjectKubernetes
    let mcp: ProjectMCP
    let editProject: () -> Void

    var body: some View {
        Group {
            if model.clusters.isEmpty {
                empty
            } else {
                HSplitView {
                    sidebar
                        .frame(minWidth: 180, idealWidth: 210, maxWidth: 260)
                    Group {
                        if let selection = model.selection, let cluster = model.cluster(selection.context),
                           let kind = selection.kind == KubeSelection.overview ? KubeKind.pods : KubeKind.all.first(where: { $0.id == selection.kind }) {
                            switch cluster.state {
                            case .connected where selection.kind == KubeSelection.overview:
                                KubeOverviewPage(cluster: cluster) { model.open($0, in: cluster.context.name) }
                                    .id(selection)
                            case .connected:
                                KubeListPage(cluster: cluster, state: cluster.list(kind)) { model.open($0, in: cluster.context.name) }
                                    .id(selection)
                            case .connecting:
                                VStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Connecting to \(cluster.context.name)…").foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            case .failed(let message):
                                // Said where the list would be, not only in the sidebar's small print.
                                VStack(spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(StudioColor.failure)
                                    Text("\(cluster.context.name) didn't answer").font(.headline)
                                    Text(verbatim: message)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: 460)
                                    note("If the cluster is reached through a VPN, connect it first.")
                                    Button("Connect Again") { Task { await cluster.reconnect() } }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        } else {
                            note("Choose a cluster and a kind on the left.")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: mcp.kubeTargets()) { await model.sync(mcp.kubeTargets()) }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "helm")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            if model.isLoading {
                Text("Reading the kubeconfig…")
            } else {
                Text("No clusters in this project")
                    .font(.headline)
                note("Add the Kubernetes MCP server to the project and list the contexts it may use. Agents work with the clusters through it, and you see them here, read only. Production contexts are never opened.")
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button("Add a Cluster…", action: editProject)
            }
            if let error = model.error {
                Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
            ForEach(model.clusters, id: \.context.name) { cluster in
                Section {
                    switch cluster.state {
                    case .connecting:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Connecting…").foregroundStyle(.secondary)
                        }
                    case .failed(let message):
                        Text(verbatim: message)
                            .font(.caption)
                            .foregroundStyle(StudioColor.failure)
                            .lineLimit(5)
                            .help(Text(verbatim: message))
                    case .connected:
                        Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                            .tag(KubeSelection(context: cluster.context.name, kind: KubeSelection.overview))
                        ForEach(KubeKind.all) { kind in
                            Label(LocalizedStringKey(kind.title), systemImage: kind.symbol)
                                .tag(KubeSelection(context: cluster.context.name, kind: kind.id))
                        }
                    }
                } header: {
                    HStack {
                        Image(systemName: "helm")
                        Text(verbatim: cluster.context.name)
                        if case .connected(let version) = cluster.state {
                            Text(verbatim: version).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            Task { await cluster.reconnect() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Connect again")
                        .accessibilityLabel("Connect again")
                    }
                }
            }
            let forwards = model.clusters.flatMap { cluster in cluster.forwards.map { (cluster, $0) } }
            if !forwards.isEmpty {
                Section("Port Forwards") {
                    ForEach(forwards, id: \.1.id) { cluster, item in
                        KubeForwardRow(item: item) { cluster.stop(item) }
                    }
                }
            }
            if let error = model.error {
                Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure)
            }
        }
        .innerSidebar()
    }
}

/// A kind's objects in a cluster: the namespace, a search, the table, and the picked object beside it. The list
/// is read again every 15 seconds while it's shown.
private struct KubeListPage: View {
    @Bindable var cluster: KubeCluster
    @Bindable var state: KubeListState
    let open: (KubeLink) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HSplitView {
                table
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                if let row = state.pickedRow, let client = cluster.client {
                    KubeObjectView(state: state, row: row, client: client, cluster: cluster, open: open)
                        .frame(minWidth: 320, idealWidth: 480, maxWidth: 900, maxHeight: .infinity)
                }
            }
        }
        .task(id: "\(cluster.namespace)|\(cluster.client != nil)") {
            guard let client = cluster.client else { return }
            if state.namespaceRead != cluster.namespace { state.reset() }
            state.namespaceRead = cluster.namespace
            while !Task.isCancelled {
                await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                #if DEBUG
                // `-StudioKubePick prefix` picks that pod, `-StudioKubeShell YES` opens its shell, `-StudioKubeForward
                // port` forwards that port: for screenshots.
                let defaults = UserDefaults.standard
                if state.picked == nil, let wanted = defaults.string(forKey: "StudioKubePick"), let row = state.rows.first(where: { $0.name.contains(wanted) }) {
                    state.picked = row.id
                    if defaults.bool(forKey: "StudioKubeShell") { state.tab = .shell }
                    if let tab = defaults.string(forKey: "StudioKubeTab").flatMap(KubeListState.Tab.init(rawValue:)) { state.tab = tab }
                    if let port = defaults.string(forKey: "StudioKubeForward").flatMap(Int.init) {
                        try? await cluster.forward(pod: row.name, namespace: row.namespace ?? "", port: port, localPort: 0)
                    }
                }
                #endif
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onChange(of: state.picked) { state.forgetPicked() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: state.kind.symbol).foregroundStyle(.secondary)
            Text(LocalizedStringKey(state.kind.title)).font(.headline)
            Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
            Spacer()
            if state.kind.namespaced {
                Picker("Namespace", selection: $cluster.namespace) {
                    if cluster.namespaceFilter.isEmpty { Text("All namespaces").tag("") } else { Text("All allowed").tag("") }
                    ForEach(cluster.namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .frame(maxWidth: 240)
            }
            TextField("Search", text: $state.search, prompt: Text("Search"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
            Group {
                if let remaining = state.remaining, state.hasMore, state.search.isEmpty {
                    Text("\(state.rows.count) of \(state.rows.count + remaining)")
                } else {
                    Text(verbatim: state.hasMore && state.search.isEmpty ? "\(state.shown.count)+" : "\(state.shown.count)")
                }
            }
            .monospacedDigit()
            .foregroundStyle(.secondary)
            Button {
                Task {
                    if let client = cluster.client { await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) }
                }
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

    @ViewBuilder private var table: some View {
        if let error = state.error {
            SQLProblem(text: error)
        } else if state.loadedAt == nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if state.rows.isEmpty {
            note("Nothing here.").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            KubeTable(columns: state.columns, rows: state.shown, picked: $state.picked,
                      sort: Binding(get: { state.sort }, set: { state.sort = $0 }), open: open,
                      hiding: cluster.namespace.isEmpty ? [] : ["namespace"]) {
                if state.hasMore {
                    Button("Load more") {
                        Task { if let client = cluster.client { await state.more(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) } }
                    }
                    .disabled(state.isLoading)
                    .controlSize(.small)
                    .padding(8)
                }
            }
        }
    }
}

/// Rows of objects in a grid, as OpenLens draws them: status badges, usage bars, container squares, links to
/// owners and nodes; a click on a column's title sorts by it, a click on a row picks it.
private struct KubeTable<Footer: View>: View {
    let columns: [KubeColumn]
    let rows: [KubeRow]
    @Binding var picked: String?
    var sort: Binding<(column: String, ascending: Bool)?>? = nil
    var open: ((KubeLink) -> Void)? = nil
    /// Columns left out: Namespace when one namespace is shown.
    var hiding: Set<String> = []
    @ViewBuilder var footer: () -> Footer

    private var visible: [Int] { columns.indices.filter { !hiding.contains(columns[$0].id) } }

    var body: some View {
        let widths = columnWidths
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                Section {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        HStack(spacing: 0) {
                            ForEach(visible, id: \.self) { column in
                                KubeCellView(cell: row.cells[column], open: open)
                                    .frame(width: widths[column], alignment: columns[column].trailing ? .trailing : .leading)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .frame(height: 28)
                        .background(picked == row.id ? AnyShapeStyle(StudioColor.accent.opacity(0.22))
                                    : index.isMultiple(of: 2) ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary.opacity(0.25)))
                        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline.opacity(0.6)).frame(height: 0.5) }
                        .contentShape(Rectangle())
                        .onTapGesture { picked = picked == row.id ? nil : row.id }
                    }
                    footer()
                } header: {
                    HStack(spacing: 0) {
                        ForEach(visible, id: \.self) { index in
                            let column = columns[index]
                            header(column)
                                .frame(width: widths[index], alignment: column.trailing ? .trailing : .leading)
                                .padding(.horizontal, 8)
                        }
                    }
                    .frame(height: 28)
                    .background(.bar)
                    .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1) }
                }
            }
            .font(.system(size: 12))
        }
    }

    @ViewBuilder private func header(_ column: KubeColumn) -> some View {
        let current = sort?.wrappedValue
        let title = HStack(spacing: 3) {
            Text(LocalizedStringKey(column.title))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if current?.column == column.id {
                Image(systemName: current?.ascending == true ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }
        if let sort {
            Button {
                // Ascending, then descending, then the API server's order again.
                if current?.column != column.id { sort.wrappedValue = (column.id, true) }
                else if current?.ascending == true { sort.wrappedValue = (column.id, false) }
                else { sort.wrappedValue = nil }
            } label: { title }
            .buttonStyle(.plain)
        } else {
            title
        }
    }

    private var columnWidths: [CGFloat] {
        columns.indices.map { column in
            let sample = rows.prefix(300)
            if sample.contains(where: { column < $0.cells.count && $0.cells[column].ratio != nil }) { return 170 }
            if let dots = sample.map({ column < $0.cells.count ? $0.cells[column].dots.count : 0 }).max(), dots > 0 {
                return max(CGFloat(dots) * 14, 80)
            }
            let longest = sample.map { column < $0.cells.count ? $0.cells[column].text.count + ($0.cells[column].badge ? 3 : 0) : 0 }.max() ?? 0
            let limit: CGFloat = column == 0 ? 400 : 320
            return min(limit, max(44, CGFloat(max(longest, columns[column].title.count + 2)) * 7.4))
        }
    }
}

/// One cell: a badge, a bar with its amount, container squares, a link, or text in its tone.
private struct KubeCellView: View {
    let cell: KubeCell
    let open: ((KubeLink) -> Void)?

    var body: some View {
        Group {
            if !cell.dots.isEmpty {
                HStack(spacing: 3) {
                    ForEach(Array(cell.dots.enumerated()), id: \.offset) { _, dot in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(KubeStyle.color(dot.tone))
                            .frame(width: 10, height: 10)
                            .help(Text(verbatim: dot.help))
                    }
                }
            } else if cell.badge {
                Text(LocalizedStringKey(cell.text))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .foregroundStyle(KubeStyle.color(cell.tone))
                    .background(KubeStyle.color(cell.tone).opacity(0.16), in: Capsule())
            } else if let ratio = cell.ratio {
                HStack(spacing: 8) {
                    KubeBar(ratio: ratio, tone: cell.tone)
                        .frame(width: 56, height: 5)
                    Text(verbatim: cell.text)
                        .monospacedDigit()
                        .foregroundStyle(KubeStyle.color(cell.tone))
                        .lineLimit(1)
                }
            } else if let link = cell.link, let open {
                Button { open(link) } label: {
                    Text(verbatim: cell.text).foregroundStyle(StudioColor.accent).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
            } else {
                Text(verbatim: cell.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()
                    .foregroundStyle(cell.tone == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(cell.tone)))
            }
        }
        .help(cell.help.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
    }
}

/// A thin bar filled to a share, coloured by how full it is.
struct KubeBar: View {
    let ratio: Double
    let tone: KubeTone

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(StudioColor.track)
                Capsule().fill(KubeStyle.color(tone)).frame(width: max(2, geometry.size.width * min(1, max(0, ratio))))
            }
        }
    }
}

enum KubeStyle {
    static func color(_ tone: KubeTone) -> Color {
        switch tone {
        case .ok: StudioColor.success
        case .warning: .orange
        case .failure: StudioColor.failure
        case .muted: .secondary
        case .info: StudioColor.accent
        case .plain: .primary
        }
    }
}

/// The picked object: its JSON (a Secret's values hidden), a pod's logs, its events.
private struct KubeObjectView: View {
    @Bindable var state: KubeListState
    let row: KubeRow
    let client: KubeClient
    let cluster: KubeCluster
    let open: (KubeLink) -> Void
    @State private var forwarding = false
    @State private var logFilter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if row.tone != .plain {
                    Circle().fill(KubeStyle.color(row.tone)).frame(width: 8, height: 8)
                }
                Text(verbatim: row.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                if state.kind == .pods || state.kind == .services {
                    Button {
                        forwarding = true
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.borderless)
                    .help("Forward a Port…")
                    .accessibilityLabel("Forward a Port…")
                }
                if cluster.allowsChanges, state.kind.scales || state.kind.restarts || state.kind == .pods {
                    KubeChangeMenu(row: row, kind: state.kind, client: client) {
                        await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            HStack(spacing: 8) {
                Text(verbatim: [String(localized: String.LocalizationValue(state.kind.title)), row.namespace].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Picker("Show", selection: $state.tab) {
                    Text("Details").tag(KubeListState.Tab.details)
                    if state.kind == .pods {
                        Text("Logs").tag(KubeListState.Tab.logs)
                        Text("Shell").tag(KubeListState.Tab.shell)
                    }
                    Text("Events").tag(KubeListState.Tab.events)
                    Text(verbatim: "JSON").tag(KubeListState.Tab.object)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch (state.tab == .logs || state.tab == .shell) && state.kind != .pods ? .details : state.tab {
            case .details:
                KubeDetailsView(kind: state.kind, row: row, client: client, open: open)
            case .object:
                monospaced(row.object.shown().pretty())
            case .logs:
                logs
            case .shell:
                KubeShellView(state: state, row: row, client: client)
            case .events:
                events
            }
        }
        .sheet(isPresented: $forwarding) {
            KubeForwardSheet(row: row, kind: state.kind, client: client, cluster: cluster)
        }
        .task(id: "\(row.id)|\(state.tab)|\(state.container)") {
            switch state.tab {
            case .logs where state.kind == .pods: await state.loadLogs(client)
            case .events: await state.loadEvents(client)
            default: break
            }
        }
    }

    private var logs: some View {
        VStack(spacing: 0) {
            HStack {
                let containers = KubeListState.containers(of: row)
                if containers.count > 1 {
                    Picker("Container", selection: $state.container) {
                        ForEach(containers, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .fixedSize()
                }
                Text("The last 1000 lines").foregroundStyle(.secondary)
                Spacer()
                TextField("Filter", text: $logFilter, prompt: Text("Filter"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                Button("Read again") { Task { await state.loadLogs(client) } }
                    .buttonStyle(.borderless)
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            if let error = state.logsError {
                SQLProblem(text: error)
            } else if let logs = state.logs {
                if logs.isEmpty { note("No lines.").frame(maxWidth: .infinity, maxHeight: .infinity) } else { KubeLogView(text: logs, filter: logFilter) }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private var events: some View {
        if let events = state.events {
            if events.isEmpty {
                note("No events in the last hour or so; the cluster keeps them briefly.").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                KubeTable(columns: KubeKind.events.columns, rows: events, picked: .constant(nil), open: open) { EmptyView() }
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func monospaced(_ text: String, scrollsToEnd: Bool = false) -> some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear { if scrollsToEnd { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}
