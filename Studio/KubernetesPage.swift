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
    /// The kind its Helm Releases page goes by.
    static let helm = "helm"
    /// The kind its Doctor page goes by.
    static let doctor = "doctor"
    /// The kind its Topology page goes by.
    static let topology = "topology"
}

/// The project's clusters: the contexts its Kubernetes MCP servers allow, read straight from their API servers.
@MainActor
@Observable
final class ProjectKubernetes {
    /// What the page shows; its cluster opens in the navigator, so the pick shows there.
    var selection: KubeSelection? {
        didSet { if let context = selection?.context { NavigatorFolding.shared.set("kube", context, open: true) } }
    }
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
        var issues: [String] = []
        error = nil
        stamps = Self.stamps(of: targets)
        // Every server's kubeconfig first: a server with no list leaves out what another shows (`KubeClusterChoice`).
        var read: [[KubeContext]?] = []
        for target in targets {
            do {
                read.append(try await KubeConfig.load(path: target.kubeconfig).contexts)
            } catch {
                read.append(nil)
                issues.append(target.name + " · " + error.localizedDescription)
            }
        }
        let choices = KubeClusterChoice.choose(targets.indices.map { .init(allowed: targets[$0].contexts, contexts: read[$0] ?? []) })
        guard self.targets == targets else { return }
        let counts = Dictionary(grouping: choices.flatMap { $0 }, by: \.name)
        var stillDisconnected = Set<String>()
        for (index, target) in targets.enumerated() {
            guard let contexts = read[index] else { continue }
            let chosen = choices[index]
            for context in chosen {
                let duplicate = (counts[context.name]?.count ?? 0) > 1
                let key = duplicate ? target.name + "\u{1F}" + context.name : context.name
                let kept = clusters.first { $0.server == target.name && $0.context == context && $0.namespaceFilter == target.namespaces && $0.allowsChanges == target.allowsChanges && $0.kubeconfig == target.kubeconfig }
                let cluster = kept ?? KubeCluster(context, namespaces: target.namespaces, allowsChanges: target.allowsChanges, kubeconfig: target.kubeconfig)
                // Named as the user named its server; a server of several contexts names each by its context — the
                // server's name, the same on every row, pushed the part that tells them apart out of sight.
                if let kept, disconnected.contains(kept.navigatorID) { stillDisconnected.insert(key) }
                cluster.navigatorID = key
                cluster.title = chosen.count == 1 ? target.name : (duplicate ? target.name + " · " + context.name : context.name)
                cluster.server = target.name
                found.append(cluster)
            }
            let missing = target.contexts.filter { name in !contexts.contains { $0.name == name } }
            if !missing.isEmpty {
                issues.append(target.name + " · " + String(localized: "Not in the kubeconfig: \(missing.joined(separator: ", "))"))
            }
        }
        for cluster in clusters where !found.contains(where: { $0 === cluster }) { cluster.close() }
        error = issues.isEmpty ? nil : issues.joined(separator: "\n")
        disconnected = stillDisconnected
        clusters = found
        for cluster in found where cluster.client == nil && !disconnected.contains(cluster.navigatorID) { Task { await cluster.connect() } }
        if selection == nil || !found.contains(where: { $0.navigatorID == selection?.context }) {
            #if DEBUG
            // `-StudioKube context/kind` opens that list, for screenshots.
            if let wanted = UserDefaults.standard.string(forKey: "StudioKube")?.split(separator: "/"), wanted.count == 2 {
                selection = KubeSelection(context: String(wanted[0]), kind: String(wanted[1]))
                return
            }
            #endif
            // Nothing opens by itself: the page waits for a cluster to be chosen in the panel.
            selection = nil
        }
    }

    /// Reads the kubeconfigs again though the servers are the same: a context joined or left them.
    func reload(_ targets: [ProjectMCP.KubeTarget]) async {
        self.targets = nil
        await sync(targets)
    }

    /// When each kubeconfig read last changed: a context added or removed by kubectl, a cloud CLI or another page
    /// showed only once the servers changed.
    private var stamps: [String: Date] = [:]

    /// Reads the kubeconfigs again if one of them changed on disk since they were read.
    func reloadIfChanged(_ targets: [ProjectMCP.KubeTarget]) async {
        guard targets == self.targets, Self.stamps(of: targets) != stamps else { return }
        await reload(targets)
    }

    private static func stamps(of targets: [ProjectMCP.KubeTarget]) -> [String: Date] {
        var stamps: [String: Date] = [:]
        for path in Set(targets.flatMap { KubeConfigFile.paths($0.kubeconfig) }) {
            stamps[path] = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date ?? .distantPast
        }
        return stamps
    }

    func cluster(_ name: String) -> KubeCluster? { clusters.first { $0.navigatorID == name } }

    /// Clusters the user disconnected: nothing is read from them, nor connects on its own, until `connectAgain`.
    private(set) var disconnected: Set<String> = []

    /// Closes a cluster — its forwards, shells and watches go with it — leaving a fresh, unconnected one in its place.
    func disconnect(_ name: String) {
        guard let index = clusters.firstIndex(where: { $0.navigatorID == name }) else { return }
        disconnected.insert(name)
        if selection?.context == name { selection = nil }
        let old = clusters[index]
        old.close()
        clusters[index] = KubeCluster(old.context, namespaces: old.namespaceFilter, allowsChanges: old.allowsChanges, kubeconfig: old.kubeconfig)
        clusters[index].navigatorID = old.navigatorID
        clusters[index].title = old.title
        clusters[index].server = old.server
    }

    func connectAgain(_ name: String) async {
        disconnected.remove(name)
        guard let cluster = cluster(name) else { return }
        await cluster.connect()
        guard self.cluster(name) === cluster, !disconnected.contains(name) else { return }
        if selection == nil { selection = KubeSelection(context: name, kind: KubeSelection.overview) }
    }

    /// Goes to the object a link names: its kind's list in the same cluster, with it picked.
    func open(_ link: KubeLink, in context: String) {
        guard let cluster = cluster(context), let kind = cluster.kind(link.kind) else { return }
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
    /// A UI key only. API and Helm requests always use the original context.
    var navigatorID: String
    /// The namespaces the project's server limits it to; any when empty.
    let namespaceFilter: [String]
    /// Whether its server allows scale, restart and pod delete (`READ_ONLY_MODE=false`); the page follows it.
    let allowsChanges: Bool
    private(set) var state = State.connecting
    private(set) var client: KubeClient?
    private(set) var namespaces: [String] = []
    /// The kinds its CustomResourceDefinitions make, by API group; none when the user may not list them.
    private(set) var customKinds: [KubeKind] = []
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

    /// The kubeconfig its server names (KUBECONFIG), for helm; kubectl's own when nil.
    let kubeconfig: String?
    /// The name it shows under: its MCP server's, as the user gave it; the context's until it is known.
    var title: String
    /// The project's MCP server it comes through, by name.
    var server = ""
    /// The cluster's Helm releases, once read.
    let helm = KubeHelmState()
    /// The cluster's last check-up.
    let doctor = KubeDoctorState()
    let topology = KubeTopologyState()
    /// Where its charts come from: a Prometheus-compatible store, looked for once.
    enum MetricsStore { case unknown, looking, found(KubeMetricsSource), none }
    private(set) var metricsStore = MetricsStore.unknown

    func findMetricsStore() async {
        guard case .unknown = metricsStore, let client else { return }
        metricsStore = .looking
        metricsStore = await client.metricsSource().map { .found($0) } ?? .none
    }

    init(_ context: KubeContext, namespaces: [String], allowsChanges: Bool, kubeconfig: String?) {
        self.context = context
        navigatorID = context.name
        title = context.name
        self.kubeconfig = kubeconfig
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
            customKinds = (try? await client.customKinds()) ?? []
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

    /// A built-in kind or one of the cluster's custom ones, by id.
    func kind(_ id: String) -> KubeKind? {
        KubeKind.all.first { $0.id == id } ?? customKinds.first { $0.id == id }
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
    enum Tab: String { case details, object, logs, shell, events, metrics }

    let kind: KubeKind

    /// Pods, nodes and the workloads whose pods are known by name have charts.
    static func hasMetrics(_ kind: KubeKind) -> Bool {
        ["pods", "nodes", "deployments", "statefulsets", "daemonsets"].contains(kind.id)
    }
    /// The objects read, as the API server gave them; the rows are built from them and what they use.
    private var objects: [JSONNode] = []
    private var usage = KubeUsageContext()
    private(set) var rows: [KubeRow] = []
    private(set) var error: String?
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    /// How many objects are read: a page at first, more when the table is scrolled to its end; a cluster may hold thousands of pods.
    private(set) var wanted = KubeListState.page
    /// Objects the API server has beyond those read, when it says; nil when it doesn't, 0 when none.
    private(set) var remaining: Int?
    private(set) var hasMore = false
    var namespaceRead: String?
    static let page = 200
    var search = ""
    /// How the table is sorted; the API server's order when empty.
    var order: [KubeRowOrder] = []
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
        if !order.isEmpty { shown.sort(using: order) }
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

/// The project's Kubernetes page, as OpenLens has it but laid out as Code: the kind's objects in the middle, the picked
/// one beside them (its object, a pod's logs, its events), clusters and kinds in the navigator. What changes the
/// cluster asks first.
struct KubernetesPage: View {
    let model: ProjectKubernetes
    let mcp: ProjectMCP
    let editProject: () -> Void
    /// Contexts that joined the kubeconfig and those that left it, for the project's allowed ones.
    var contextsChanged: (_ added: [String], _ removed: [String]) -> Void = { _, _ in }
    /// Takes a context out of its server — the server's shown contexts given, for one that lists none — and the
    /// server with it when it was its last.
    var removeContext: (_ server: String, _ context: String, _ shown: [String]) -> Void = { _, _, _ in }
    /// The cluster asked about in Remove from Project, while the question is open.
    @State private var removing: KubeCluster?
    @State private var removeNote: String?
    /// Makes the project's Kubernetes server allow changes, or read only again.
    var allowChanges: (Bool) -> Void = { _ in }
    /// The cluster whose changes are asked to be allowed, while the question is open.
    @State private var allowing: KubeCluster?
    /// Create a Local Cluster or Connect a Managed Cluster, while it is open.
    @State private var makingCluster: KubeClusterMaking?
    /// What the last of them added, shown under the clusters until closed.
    @State private var madeCluster: String?
    @State private var addingClusters = false
    /// Clusters open in the navigator, as a database connection opens: folded until the user opens one, kept
    /// between launches.
    private var folding: NavigatorFolding { .shared }
    /// The cluster Go to Resource searches, while it is open.
    @State private var goingTo: KubeCluster?

    /// Over the cluster's pages: why Scale, Restart, Delete and Helm are off, and the way to turn them on here.
    private func readOnlyBanner(_ cluster: KubeCluster) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").foregroundStyle(StudioColor.waiting)
            Text("\(cluster.context.name) is read only in this project: Scale, Restart, Delete, Apply and Helm are off.")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Allow Changes…") { allowing = cluster }
                .controlSize(.small)
        }
        .accessibilityElement(children: .combine)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(StudioColor.waiting.opacity(0.12))
    }

    var body: some View {
        Group {
            if model.clusters.isEmpty {
                empty
            } else {
                // The clusters are the project's navigator, placed as the file tree is in Code.
                ProjectNavigatorSplit {
                    Group {
                        if let selection = model.selection, let cluster = model.cluster(selection.context),
                           let kind = [KubeSelection.overview, KubeSelection.helm, KubeSelection.doctor, KubeSelection.topology].contains(selection.kind) ? KubeKind.pods : cluster.kind(selection.kind) {
                            switch cluster.state {
                            case .connected where selection.kind == KubeSelection.topology:
                                KubeTopologyPage(cluster: cluster, state: cluster.topology) { model.open($0, in: cluster.navigatorID) }
                                    .id(selection)
                            case .connected where selection.kind == KubeSelection.doctor:
                                KubeDoctorPage(cluster: cluster, state: cluster.doctor) { model.open($0, in: cluster.navigatorID) }
                                    .id(selection)
                            case .connected where selection.kind == KubeSelection.helm:
                                KubeHelmPage(cluster: cluster, state: cluster.helm, editProject: editProject)
                                    .id(selection)
                            case .connected where selection.kind == KubeSelection.overview:
                                KubeOverviewPage(cluster: cluster) { model.open($0, in: cluster.navigatorID) }
                                    .id(selection)
                            case .connected:
                                KubeListPage(cluster: cluster, state: cluster.list(kind), editProject: editProject) { model.open($0, in: cluster.navigatorID) }
                                    .id(selection)
                            case .connecting:
                                VStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Connecting to \(cluster.context.name)…").foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            case .failed(let message):
                                // Said where the list would be, not only in the sidebar's small print.
                                ConnectionUnreachable(name: cluster.context.name, message: message, hint: "If the cluster is reached through a VPN, connect it first.") {
                                    Task { await cluster.reconnect() }
                                }
                            }
                        } else {
                            clusterOverview
                        }
                    }
                    .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let cluster = model.selection.flatMap({ model.cluster($0.context) }), case .connected = cluster.state {
                            VStack(spacing: 0) {
                                if let environment = cluster.context.environment {
                                    KubeEnvironmentStrip(name: cluster.context.name, environment: environment)
                                }
                                if !cluster.allowsChanges { readOnlyBanner(cluster) }
                            }
                        }
                    }
                } navigator: {
                    VStack(spacing: 0) {
                        NavigatorPanel(title: "Clusters (\(model.clusters.count))", symbol: "helm") { sidebar }
                        // Adding and removing at the list's foot, as on every page; removing asks, as the menu's does.
                        ListFoot(remove: chosenCluster.map { cluster in { removing = cluster } }, removeHelp: "Remove the chosen cluster from the project") {
                            ListFootAdd.button("Add clusters from a kubeconfig file or the clipboard, create a local one, connect a managed one or install k3s") { addingClusters = true }
                        }
                    }
                }
            }
        }
        .confirmationDialog(Text("Allow changes in \(allowing?.context.name ?? "")?"),
                            isPresented: Binding(get: { allowing != nil }, set: { if !$0 { allowing = nil } }), presenting: allowing) { _ in
            Button("Allow Changes", role: .destructive) { allowChanges(true); allowing = nil }
            Button("Cancel", role: .cancel) { allowing = nil }
        } message: { cluster in
            Text(cluster.context.looksLikeProduction
                 ? "This looks like a production cluster. Scale, Restart, Delete, Apply and Helm will change it, for you and the project's agents; each still asks first."
                 : "Scale, Restart, Delete, Apply and Helm will change the cluster, for you and the project's agents; each still asks first. The project's Kubernetes server is set to READ_ONLY_MODE=false.")
        }
        .task(id: mcp.kubeTargets()) {
            await model.sync(mcp.kubeTargets())
            #if DEBUG
            // `-StudioDisconnect context` disconnects that cluster, for screenshots.
            if let name = UserDefaults.standard.string(forKey: "StudioDisconnect") { model.disconnect(name) }
            #endif
        }
        .onAppear { Task { await model.reloadIfChanged(mcp.kubeTargets()) } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.reloadIfChanged(mcp.kubeTargets()) }
        }
        .focusedSceneValue(\.goToResource, connectedCluster.map { cluster in ProjectMenuAction { goingTo = cluster } })
        .sheet(item: $makingCluster) { making in
            KubeClusterMakingSheet(making: making, kubeconfig: kubeconfig, added: { outcome in
                madeCluster = outcome.summary
                contextsChanged(outcome.added, [])
                Task { await model.reload(mcp.kubeTargets()) }
            }, deleted: { context in
                contextsChanged([], [context])
                Task { await model.reload(mcp.kubeTargets()) }
            }) { makingCluster = nil }
        }
        .sheet(isPresented: $addingClusters) {
            KubeAddClustersSheet(kubeconfig: kubeconfig, added: { outcome in
                contextsChanged(outcome.added, [])
                Task { await model.reload(mcp.kubeTargets()) }
            }, deleted: { context in
                contextsChanged([], [context])
                Task { await model.reload(mcp.kubeTargets()) }
            }) { addingClusters = false }
        }
        .confirmationDialog(Text("Remove \(removing?.title ?? "") from the project?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { cluster in
            Button("Remove from the Project") { remove(cluster, fromKubeconfig: false) }
            if !sharedWithAnother(cluster) {
                Button("Remove from the Project and the Kubeconfig", role: .destructive) { remove(cluster, fromKubeconfig: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { cluster in
            let last = model.clusters.filter { $0.server == cluster.server }.count < 2
            Text(last ? "It is the last cluster of the server \(cluster.server): the server goes with it. The kubeconfig keeps the context unless it goes too; the old file is kept beside it."
                      : "The server \(cluster.server) stops showing context \(cluster.context.name). The kubeconfig keeps it unless it goes too; the old file is kept beside it.")
        }
        .sheet(item: $goingTo) { cluster in
            KubeGoToResource(cluster: cluster, open: { go(to: $0, in: cluster) }, close: { goingTo = nil })
        }
        #if DEBUG
        .task(id: connectedCluster?.navigatorID) {
            if UserDefaults.standard.string(forKey: "StudioKubeGoTo") != nil, let cluster = connectedCluster { goingTo = cluster }
            // `-StudioKubeNewCluster local|cloud` opens that sheet, for screenshots.
            if let making = UserDefaults.standard.string(forKey: "StudioKubeNewCluster").flatMap(KubeClusterMaking.init(rawValue:)), connectedCluster != nil {
                makingCluster = making
            }
        }
        #endif
    }

    /// The kubeconfig the project's first Kubernetes server reads: the one it names, else ~/.kube/config.
    private var kubeconfig: URL {
        let named = mcp.kubeTargets().first?.kubeconfig?.split(separator: ":").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return named.isEmpty ? KubeConfigImport.defaultTarget : URL(filePath: (named as NSString).expandingTildeInPath)
    }

    /// Takes the cluster out of its own server — the server goes with its last cluster — and, when asked and no
    /// other server shows it, its context out of the kubeconfig too.
    private func remove(_ cluster: KubeCluster, fromKubeconfig: Bool) {
        let shown = model.clusters.filter { $0.server == cluster.server }.map(\.context.name)
        removeContext(cluster.server, cluster.context.name, shown)
        if fromKubeconfig {
            let file = cluster.kubeconfig.flatMap { $0.split(separator: ":").first.map { URL(filePath: (String($0) as NSString).expandingTildeInPath) } }
                ?? KubeConfigImport.defaultTarget
            Task {
                do {
                    let gone = try await KubeConfigImport.remove(contexts: [cluster.context.name], from: file)
                    removeNote = gone.isEmpty
                        ? String(localized: "\(file.path(percentEncoded: false)) has no context \(cluster.context.name): nothing was removed from it.")
                        : String(localized: "Removed from \(file.path(percentEncoded: false)): \(gone.joined(separator: ", ")); a copy of the old file is beside it.")
                } catch {
                    removeNote = error.localizedDescription
                }
            }
        }
        Task { await model.reload(mcp.kubeTargets()) }
    }

    private var chosenCluster: KubeCluster? {
        model.selection.flatMap { model.cluster($0.context) }
    }

    /// Whether another server of the project shows the cluster's context too: then the kubeconfig keeps it.
    private func sharedWithAnother(_ cluster: KubeCluster) -> Bool {
        // A server with no list shows every context.
        mcp.kubeTargets().contains { $0.name != cluster.server && ($0.contexts.contains(cluster.context.name) || $0.contexts.isEmpty) }
    }

    /// The cluster picked in the navigator, once it answers.
    private var connectedCluster: KubeCluster? {
        guard let selection = model.selection, let cluster = model.cluster(selection.context), case .connected = cluster.state else { return nil }
        return cluster
    }

    /// Opens what Go to Resource found: a Helm release on the Helm page, anything else picked in its kind's list.
    private func go(to object: KubeObjectName, in cluster: KubeCluster) {
        if object.kind == KubeSelection.helm {
            cluster.helm.search = ""
            cluster.helm.picked = "\(object.namespace ?? "")/\(object.name)"
            model.selection = KubeSelection(context: cluster.navigatorID, kind: KubeSelection.helm)
        } else {
            model.open(KubeLink(kind: object.kind, name: object.name, namespace: object.namespace), in: cluster.navigatorID)
        }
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
                Text("Add the Kubernetes MCP server to the project and list the contexts it may use. Agents work with the clusters through it, and you see them here, read only.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button("Add a Cluster…", action: editProject)
                if !mcp.kubeTargets().isEmpty {
                    HStack {
                        Button("Create a Local Cluster…") { makingCluster = .local }
                        Button("Connect a Managed Cluster…") { makingCluster = .cloud }
            Button("Install k3s on Your Servers…") { makingCluster = .k3s }
                    }
                }
            }
            if let error = model.error {
                Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var clusterOverview: some View {
        ConnectionOverview(title: "Choose a Cluster", hint: "Select a cluster to open its overview, or choose a resource in the side panel.") {
            ForEach(NavigatorOrder.shared.sorted(model.clusters, "kube", name: \.navigatorID), id: \.navigatorID) { cluster in
                let name = cluster.navigatorID
                let disconnected = model.disconnected.contains(name)
                ConnectionChoice(name: cluster.title, icon: "helm", detail: cluster.title == cluster.context.name ? cluster.server : cluster.context.name,
                                 reconnect: disconnected) {
                    model.selection = KubeSelection(context: name, kind: KubeSelection.overview)
                    if disconnected { Task { await model.connectAgain(name) } }
                }
            }
            Button("Add Clusters…") { addingClusters = true }.padding(.top, 10)
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
            // In the order the user dragged them into.
            let clusters = NavigatorOrder.shared.sorted(model.clusters, "kube", name: \.navigatorID)
            ForEach(clusters, id: \.navigatorID) { cluster in
                if model.disconnected.contains(cluster.navigatorID) {
                    DisconnectedConnection(icon: "helm", name: cluster.title, orderID: cluster.navigatorID) { Task { await model.connectAgain(cluster.navigatorID) } }
                } else {
                    DisclosureGroup(isExpanded: folding.binding("kube", cluster.navigatorID)) {
                        switch cluster.state {
                        case .connecting:
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Connecting…").foregroundStyle(.secondary)
                            }
                            .font(.body)
                        case .failed:
                            EmptyView()
                        case .connected:
                            Label("Overview", systemImage: "gauge.with.dots.needle.33percent")
                                .tag(KubeSelection(context: cluster.navigatorID, kind: KubeSelection.overview))
                            Label("Doctor", systemImage: "stethoscope")
                                .tag(KubeSelection(context: cluster.navigatorID, kind: KubeSelection.doctor))
                            Label("Topology", systemImage: "point.3.filled.connected.trianglepath.dotted")
                                .tag(KubeSelection(context: cluster.navigatorID, kind: KubeSelection.topology))
                            ForEach(KubeKind.all) { kind in
                                Label(LocalizedStringKey(kind.title), systemImage: kind.symbol)
                                    .tag(KubeSelection(context: cluster.navigatorID, kind: kind.id))
                            }
                            Label("Helm Releases", systemImage: "ferry")
                                .tag(KubeSelection(context: cluster.navigatorID, kind: KubeSelection.helm))
                            if !cluster.customKinds.isEmpty {
                                KubeCustomKindsTree(cluster: cluster)
                            }
                        }
                    } label: {
                        // As a database connection's: a chevron that folds it, the name, its version in grey, Connect Again.
                        ConnectionHeader(icon: "helm", name: cluster.title,
                                         details: [{ if case .connected(let version) = cluster.state { version } else { nil } }()],
                                         help: cluster.title != cluster.context.name ? "Context \(cluster.context.name). Connect again"
                                            : cluster.server.isEmpty || cluster.server == cluster.title ? "Connect again" : "Server \(cluster.server). Connect again",
                                         status: {
                                             switch cluster.state {
                                             case .connecting: .connecting
                                             case .connected: .connected
                                             case .failed(let message): .failed(message)
                                             }
                                         }(),
                                         isExpanded: folding.binding("kube", cluster.navigatorID),
                                         ownMenu: false, orderID: cluster.navigatorID,
                                         // The environment, only where the name says it plainly.
                                         tag: cluster.context.environment.map(ConnectionTag.init), separateDetails: true) {
                            Task { await cluster.reconnect() }
                        }
                        .onTreeAll { open in
                            withAnimation(.snappy) { folding.set("kube", cluster.navigatorID, open: open) }
                        }
                        .contextMenu {
                            Button("Connect Again") { Task { await cluster.reconnect() } }
                            Button("Disconnect") { model.disconnect(cluster.navigatorID) }
                            Divider()
                            Button("Remove from Project…") { removing = cluster }
                        }
                    }
                }
            }
            .environment(\.navigatorReorder, NavigatorReorder(kind: "kube", names: clusters.map(\.navigatorID)))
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
            if let removeNote {
                HStack(alignment: .top) {
                    Text(verbatim: removeNote).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button { self.removeNote = nil } label: {
                        Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Close")
                    .accessibilityLabel("Close")
                }
            }
            if let madeCluster {
                HStack(alignment: .top) {
                    Text(verbatim: madeCluster).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button { self.madeCluster = nil } label: {
                        Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Close")
                    .accessibilityLabel("Close")
                }
            }
        }
    }
}

/// A kind's objects in a cluster: the namespace, a search, the table, and the picked object beside it. The list
/// is read again every 15 seconds while it's shown.
private struct KubeListPage: View {
    @Bindable var cluster: KubeCluster
    @Bindable var state: KubeListState
    let editProject: () -> Void
    let open: (KubeLink) -> Void
    /// The columns the user turned off, by kind: "pods" → "node,qos".
    @AppStorage("KubeHiddenColumns") private var hiddenStore = ""
    /// Apply YAML, while its sheet is open.
    @State private var applying: KubeApplyDraft?
    /// A Secret or ConfigMap helper, while its sheet is open.
    @State private var makingSecret: KubeSecretSheet.Mode?

    private var hiddenColumns: [String: String] {
        get { (try? JSONDecoder().decode([String: String].self, from: Data(hiddenStore.utf8))) ?? [:] }
        nonmutating set { hiddenStore = (try? String(decoding: JSONEncoder().encode(newValue), as: UTF8.self)) ?? "" }
    }

    private var hidden: Set<String> {
        Set((hiddenColumns[state.kind.id] ?? "").split(separator: ",").map(String.init))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            // The picked object below the list, as the terminal is, at the page's whole width: beside it, its details
            // were squeezed into a narrow column.
            RememberedSplit(storageKey: "KubeDetailsHeight", minLeading: 140, minTrailing: 220, defaultFraction: 0.55,
                            hidesTrailing: state.pickedRow == nil || cluster.client == nil, vertical: true) {
                table
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } trailing: {
                if let row = state.pickedRow, let client = cluster.client {
                    KubeObjectView(state: state, row: row, client: client, cluster: cluster, editProject: editProject, open: open)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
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
        .sheet(item: $applying, onDismiss: {
            Task { if let client = cluster.client { await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) } }
        }) { draft in
            KubeApplySheet(cluster: cluster, draft: draft, close: { applying = nil }, open: open)
        }
        .sheet(item: $makingSecret, onDismiss: {
            Task { if let client = cluster.client { await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) } }
        }) { mode in
            KubeSecretSheet(cluster: cluster, mode: mode, close: { makingSecret = nil }, open: open)
        }
        #if DEBUG
        // `-StudioKubeApply "Deployment + Service"` opens Apply YAML with that template, `-StudioKubeSecret tls` that
        // helper: for screenshots.
        .task {
            if cluster.allowsChanges, let mode = UserDefaults.standard.string(forKey: "StudioKubeSecret").flatMap(KubeSecretSheet.Mode.init) {
                makingSecret = mode
            }
            if cluster.allowsChanges, let wanted = UserDefaults.standard.string(forKey: "StudioKubeApply"),
               let template = KubeTemplate.all.first(where: { $0.title == wanted }) {
                applying = KubeApplyDraft(text: template.text(namespace: cluster.namespace))
            }
        }
        #endif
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
            Menu {
                if cluster.allowsChanges {
                    Button("Apply YAML…") { applying = KubeApplyDraft(text: "") }
                    Section("Secrets and ConfigMaps") {
                        Button("Image Pull Secret…") { makingSecret = .registry }
                        Button("TLS Secret From Files…") { makingSecret = .tls }
                        Button("Secret or ConfigMap From a .env File…") { makingSecret = .dotEnv }
                        Button("Secret or ConfigMap From Files…") { makingSecret = .files }
                    }
                    Section("New From Template") {
                        ForEach(KubeTemplate.all) { template in
                            Button {
                                applying = KubeApplyDraft(text: template.text(namespace: cluster.namespace))
                            } label: {
                                Text(verbatim: template.title)
                                Text(verbatim: template.detail)
                            }
                        }
                    }
                } else {
                    Section("\(cluster.context.name) is read only in this project") {
                        Button("Allow Changes in the Project’s Settings…", action: editProject)
                    }
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Apply YAML or a new resource from a template")
            .accessibilityLabel("New Resource")
            Menu {
                ForEach(state.columns.filter { $0.id != "name" }) { column in
                    Toggle(LocalizedStringKey(column.title), isOn: Binding(get: { !hidden.contains(column.id) }, set: { shown in
                        var ids = hidden
                        if shown { ids.remove(column.id) } else { ids.insert(column.id) }
                        hiddenColumns[state.kind.id] = ids.sorted().joined(separator: ",")
                    }))
                }
                Divider()
                Text("Columns that don't fit are left out, the least needed first.")
            } label: {
                Image(systemName: "tablecells")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Columns")
            .accessibilityLabel("Columns")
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
            VStack(spacing: 0) {
                KubeTable(columns: state.columns.filter { column in
                              !(cluster.namespace.isEmpty ? [] : ["namespace"]).contains(column.id) && !hidden.contains(column.id)
                          },
                          all: state.columns, rows: state.shown, picked: $state.picked, order: $state.order, open: open) {
                    // The next page as the end comes into view, as a long list in Finder fills in.
                    guard state.hasMore, !state.isLoading, let client = cluster.client else { return }
                    Task { await state.more(client, namespace: cluster.namespace, filter: cluster.namespaceFilter) }
                }
            }
        }
    }
}

/// Objects in a native table, as the other pages have theirs: the kind's columns, sorted by any of them; a
/// cell may be a status, a usage bar, container states or a link to another object.
private struct KubeTable: View {
    let columns: [KubeColumn]
    /// Every column of the kind, so a cell is found by its column's place among them.
    let all: [KubeColumn]
    let rows: [KubeRow]
    @Binding var picked: String?
    @Binding var order: [KubeRowOrder]
    var open: ((KubeLink) -> Void)?
    /// Called as the last row comes into view: the next page is read then, with no button to press.
    var reachedEnd: (() -> Void)?

    var body: some View {
        GeometryReader { geometry in
            table(Self.fitting(columns, width: geometry.size.width))
        }
    }

    /// The columns that fit the width as the table lays them out (at their ideal widths), the most needed kept: a
    /// column that doesn't fit is left out rather than the table running past the edge, and the rest keep their order.
    static func fitting(_ columns: [KubeColumn], width: CGFloat) -> [KubeColumn] {
        var room = width - 24
        var kept: Set<String> = []
        for column in columns.sorted(by: { rank($0) < rank($1) }) {
            let need = self.width(column).ideal + 8
            if kept.isEmpty || need <= room {
                kept.insert(column.id)
                room -= need
            }
        }
        return columns.filter { kept.contains($0.id) }
    }

    /// How much a column is needed: the name and state first, where it runs and its labels last.
    static func rank(_ column: KubeColumn) -> Int {
        switch column.id {
        case "name": -1
        // Listed only with every namespace shown, where it tells two objects of one name apart.
        case "namespace": 0
        case "status", "ready": 1
        case "containers", "pods": 2
        case "restarts": 3
        case "cpu": 4
        case "memory": 5
        case "age", "lastSeen": 6
        case "type", "reason", "message", "keys", "schedule", "version", "roles": 7
        case "owner", "object": 10
        case "node", "ip", "clusterIP", "external", "address", "ports": 11
        case "qos": 13
        case "labels", "selector", "nodeSelector", "conditions", "taints": 14
        default: 9
        }
    }

    private func table(_ columns: [KubeColumn]) -> some View {
        Table(rows, selection: $picked, sortOrder: $order) {
            TableColumnForEach(columns) { column in
                let index = all.firstIndex(of: column) ?? 0
                TableColumn(LocalizedStringKey(column.title), sortUsing: KubeRowOrder(column: index)) { row in
                    KubeCellView(cell: row.cells[index], open: open)
                        .frame(maxWidth: .infinity, alignment: column.trailing ? .trailing : .leading)
                        .onAppear { if column == columns.first, row.id == rows.last?.id { reachedEnd?() } }
                }
                .width(min: Self.width(column).min, ideal: Self.width(column).ideal)
            }
        }
        // A new set of columns is a new table, laid out afresh for the width.
        .id(columns.map(\.id).joined(separator: ","))
    }

    static func width(_ column: KubeColumn) -> (min: CGFloat, ideal: CGFloat) {
        switch column.id {
        case "name": (140, 260)
        case "namespace": (80, 120)
        case "owner", "node", "object", "message", "rules", "labels", "selector", "conditions": (80, 160)
        case "cpu", "memory": (110, 140)
        case "containers": (44, 64)
        case "status": (70, 110)
        default: (40, 80)
        }
    }
}

/// Sorting by a column: by the cell's number where it has one, else its text.
struct KubeRowOrder: SortComparator, Hashable {
    let column: Int
    var order: SortOrder = .forward

    func compare(_ a: KubeRow, _ b: KubeRow) -> ComparisonResult {
        let x = a.cells[column].sort, y = b.cells[column].sort
        let result: ComparisonResult = x < y ? .orderedAscending : y < x ? .orderedDescending : .orderedSame
        return order == .forward ? result : result == .orderedAscending ? .orderedDescending : result == .orderedDescending ? .orderedAscending : .orderedSame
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
                        Circle()
                            .fill(KubeStyle.color(dot.tone))
                            .frame(width: 8, height: 8)
                            .help(Text(verbatim: dot.help))
                    }
                }
            } else if cell.badge {
                HStack(spacing: 5) {
                    Circle().fill(KubeStyle.color(cell.tone)).frame(width: 7, height: 7)
                    Text(verbatim: cell.text).lineLimit(1)
                        .foregroundStyle(cell.tone == .ok || cell.tone == .plain ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(cell.tone)))
                }
            } else if let ratio = cell.ratio {
                HStack(spacing: 6) {
                    Text(verbatim: cell.text)
                        .monospacedDigit()
                        .foregroundStyle(cell.tone == .ok ? AnyShapeStyle(.primary) : AnyShapeStyle(KubeStyle.color(cell.tone)))
                        .lineLimit(1)
                    KubeBar(ratio: ratio, tone: cell.tone)
                        .frame(width: 36, height: 4)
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
    let editProject: () -> Void
    let open: (KubeLink) -> Void
    @State private var forwarding = false
    @State private var logFilter = ""

    var body: some View {
        VStack(spacing: 0) {
            // One line across the page's width, as the bottom panel's header: what it is, its tabs, its actions, close.
            HStack(spacing: 8) {
                if row.tone != .plain {
                    Circle().fill(KubeStyle.color(row.tone)).frame(width: 8, height: 8)
                }
                Text(verbatim: row.name).font(.headline).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .layoutPriority(1)
                // The kind and namespace show whole or not at all: squeezed, they were a lone "P".
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: [String(localized: String.LocalizationValue(state.kind.title)), row.namespace].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                Spacer(minLength: 12)
                Picker("Show", selection: $state.tab) {
                    Text("Details").tag(KubeListState.Tab.details)
                    if state.kind == .pods {
                        Text("Logs").tag(KubeListState.Tab.logs)
                        Text("Shell").tag(KubeListState.Tab.shell)
                    }
                    if KubeListState.hasMetrics(state.kind) {
                        Text("Metrics").tag(KubeListState.Tab.metrics)
                    }
                    Text("Events").tag(KubeListState.Tab.events)
                    Text(verbatim: "YAML").tag(KubeListState.Tab.object)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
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
                if state.kind != .events {
                    KubeChangeMenu(row: row, kind: state.kind, client: client, allowed: cluster.allowsChanges, cluster: cluster.context.name,
                                   editProject: editProject) {
                        await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                    }
                }
                Button {
                    state.picked = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
                .accessibilityLabel("Close")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch (state.tab == .logs || state.tab == .shell) && state.kind != .pods || state.tab == .metrics && !KubeListState.hasMetrics(state.kind) ? .details : state.tab {
            case .details:
                KubeDetailsView(kind: state.kind, row: row, client: client, open: open, allowsChanges: cluster.allowsChanges) {
                    await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                }
            case .object:
                KubeYAMLView(kind: state.kind, row: row, client: client, allowed: cluster.allowsChanges, cluster: cluster.context.name,
                             editProject: editProject) {
                    await state.load(client, namespace: cluster.namespace, filter: cluster.namespaceFilter)
                }
            case .logs:
                logs
            case .shell:
                KubeShellView(state: state, row: row, client: client)
            case .events:
                events
            case .metrics:
                KubeMetricsView(cluster: cluster, kind: state.kind, row: row, client: client)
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
                KubeTable(columns: KubeKind.events.columns.filter { $0.id != "namespace" }, all: KubeKind.events.columns, rows: events,
                          picked: .constant(nil), order: .constant([]), open: open)
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func monospaced(_ text: String, scrollsToEnd: Bool = false) -> some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: text)
                    .font(.code(-1))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear { if scrollsToEnd { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}

/// The cluster's custom kinds in the navigator: one folder for them all, one inside it for each API group, folded
/// until opened; the open ones are remembered.
private struct KubeCustomKindsTree: View {
    let cluster: KubeCluster
    @AppStorage("KubeOpenCustomGroups") private var openGroups = ""

    private func isOpen(_ group: String) -> Binding<Bool> {
        Binding(get: { openGroups.split(separator: "\n").contains(Substring(cluster.navigatorID + "/" + group)) },
                set: { open in
                    var groups = openGroups.split(separator: "\n").map(String.init).filter { $0 != cluster.navigatorID + "/" + group }
                    if open { groups.append(cluster.navigatorID + "/" + group) }
                    openGroups = groups.joined(separator: "\n")
                })
    }

    var body: some View {
        let groups = Dictionary(grouping: cluster.customKinds) { $0.apiGroup ?? "" }
        DisclosureGroup(isExpanded: isOpen("")) {
            ForEach(groups.keys.sorted(), id: \.self) { group in
                DisclosureGroup(isExpanded: isOpen(group)) {
                    ForEach(groups[group] ?? []) { kind in
                        Label { Text(verbatim: kind.title) } icon: { Image(systemName: kind.symbol) }
                            .help(kind.id)
                            .tag(KubeSelection(context: cluster.navigatorID, kind: kind.id))
                    }
                } label: {
                    Label { Text(verbatim: group) } icon: { Image(systemName: "folder") }
                }
            }
        } label: {
            Label("Custom Resources (\(cluster.customKinds.count))", systemImage: "puzzlepiece.extension")
        }
    }
}

extension KubeEnvironment {
    /// The word that says it: the badge never leans on its color alone.
    var title: String {
        switch self {
        case .production: String(localized: "Production")
        case .preproduction: String(localized: "Preproduction")
        case .test: String(localized: "Test")
        }
    }

    /// As the tag in the clusters' list shows it, where the name needs the room.
    var short: String {
        switch self {
        case .production: String(localized: "Prod")
        case .preproduction: String(localized: "Preprod")
        case .test: String(localized: "Test")
        }
    }

    var symbol: String {
        switch self {
        case .production: "exclamationmark.octagon.fill"
        case .preproduction: "flag.fill"
        case .test: "testtube.2"
        }
    }

    var color: Color {
        switch self {
        case .production: StudioColor.failure
        case .preproduction: StudioColor.waiting
        case .test: StudioColor.success
        }
    }
}

/// Over a cluster's pages: what the cluster is, when its name says so plainly — a word, a symbol and a color.
private struct KubeEnvironmentStrip: View {
    let name: String
    let environment: KubeEnvironment

    var body: some View {
        HStack(spacing: 6) {
            Label(environment.title, systemImage: environment.symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(environment.color)
            Text(verbatim: name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(environment.color.opacity(0.10))
        .accessibilityElement(children: .combine)
    }
}
