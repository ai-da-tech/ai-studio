import Databases
import Foundation

/// How the objects of a namespace hang together, as the kuberneties extension's topology draws it, left to right:
/// ingresses → services → workloads → their ReplicaSets and Jobs → pods → the ConfigMaps, Secrets and volume
/// claims the pods use.
public struct KubeTopology: Sendable {
    public struct Node: Sendable, Hashable, Identifiable {
        public let id: String
        /// The kind's id (`pods`, `replicasets`, …), as a link opens it.
        public let kind: String
        public let name: String
        public let column: Int
        public let tone: KubeTone
        /// What it says under its name: ready/desired, a pod's status, a service's type, an ingress's hosts.
        public let status: String
    }

    public struct Edge: Sendable, Hashable {
        public let from: String
        public let to: String
    }

    public static let columns = ["Ingresses", "Services", "Workloads", "ReplicaSets and Jobs", "Pods", "Config and Storage"]
    /// More pods than this are left out, said in `truncated`.
    public static let podLimit = 400

    public let namespace: String
    /// Each column's nodes, in the order that crosses the fewest lines.
    public let columns: [[Node]]
    public let edges: [Edge]
    /// How many pods there were, when more than `podLimit`.
    public let truncated: Int?

    public internal(set) var failures: [String: String] = [:]

    public var nodes: [Node] { columns.flatMap { $0 } }

    /// Keep a selected resource's paths in the same columns and order as the full graph.
    public func focused(on id: String?) -> Self {
        guard let id, nodes.contains(where: { $0.id == id }) else { return self }
        let visible = connected(to: id)
        return Self(namespace: namespace, columns: columns.map { $0.filter { visible.contains($0.id) } },
                    edges: edges.filter { visible.contains($0.from) && visible.contains($0.to) }, truncated: truncated, failures: failures)
    }

    /// What to light up when `id` is pointed at: all it leads to, and all that leads to it or to any of those —
    /// a Deployment's ReplicaSets, pods, their config, and the services and ingresses before its pods. What leads to
    /// a ConfigMap or Secret others share is left out unless it is the one pointed at.
    public func connected(to id: String) -> Set<String> {
        var forward: [String: [String]] = [:], backward: [String: [String]] = [:]
        for edge in edges {
            forward[edge.from, default: []].append(edge.to)
            backward[edge.to, default: []].append(edge.from)
        }
        let column = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.column) })
        var found: Set<String> = [id]
        var queue = [id]
        while let next = queue.popLast() {
            for other in forward[next] ?? [] where found.insert(other).inserted { queue.append(other) }
        }
        queue = found.filter { $0 == id || column[$0] != Self.columns.count - 1 }
        var seen = Set(queue)
        while let next = queue.popLast() {
            for other in backward[next] ?? [] {
                found.insert(other)
                if seen.insert(other).inserted { queue.append(other) }
            }
        }
        return found
    }

    /// The graph from the namespace's lists, as JSON items by kind id.
    public static func build(namespace: String, lists: [String: [JSONNode]]) -> KubeTopology {
        var nodes: [String: Node] = [:]
        var edges: [Edge] = []
        var seenEdges = Set<Edge>()
        func add(_ kind: String, _ name: String, column: Int, tone: KubeTone, status: String) -> String {
            let id = "\(kind)/\(name)"
            if nodes[id] == nil { nodes[id] = Node(id: id, kind: kind, name: name, column: column, tone: tone, status: status) }
            return id
        }
        func link(_ from: String, _ to: String) {
            let edge = Edge(from: from, to: to)
            if seenEdges.insert(edge).inserted { edges.append(edge) }
        }
        func name(_ object: JSONNode) -> String { object.at("metadata", "name")?.string ?? "" }
        func uid(_ object: JSONNode) -> String { object.at("metadata", "uid")?.string ?? name(object) }
        func owner(_ object: JSONNode) -> String? {
            object.at("metadata", "ownerReferences")?.items.first { $0["controller"] == .bool(true) }?["uid"]?.string
        }

        let allPods = lists["pods"] ?? []
        let pods = Array(allPods.prefix(podLimit))
        var podIDs: [String: String] = [:]
        for pod in pods {
            let (text, tone) = KubeKind.podStatus(pod)
            podIDs[uid(pod)] = add("pods", name(pod), column: 4, tone: tone, status: text)
        }

        // Controllers, what they make, and the pods.
        var byUID: [String: String] = [:]
        for kind in ["deployments", "statefulsets", "daemonsets"] {
            for object in lists[kind] ?? [] {
                let health = KubeKind.workloadHealth(object, kind: kind)
                byUID[uid(object)] = add(kind, name(object), column: 2, tone: health.tone, status: "\(health.ready)/\(health.desired)")
            }
        }
        for job in lists["cronjobs"] ?? [] {
            let suspended = job.at("spec", "suspend") == .bool(true)
            byUID[uid(job)] = add("cronjobs", name(job), column: 2, tone: suspended ? .warning : .ok, status: job.at("spec", "schedule")?.string ?? "")
        }
        for kind in ["replicasets", "jobs"] {
            for object in lists[kind] ?? [] {
                // A Deployment's old revisions, scaled to nothing, are only noise.
                if kind == "replicasets", (object.at("spec", "replicas")?.int ?? 0) == 0, (object.at("status", "replicas")?.int ?? 0) == 0 { continue }
                let health = KubeKind.workloadHealth(object, kind: kind)
                let id = add(kind, name(object), column: 3, tone: health.tone, status: "\(health.ready)/\(health.desired)")
                byUID[uid(object)] = id
                if let owner = owner(object), let parent = byUID[owner] { link(parent, id) }
            }
        }
        for pod in pods {
            if let owner = owner(pod), let parent = byUID[owner], let id = podIDs[uid(pod)] { link(parent, id) }
        }

        // Services to the pods they select, ingresses to their services.
        var services: [String: String] = [:]
        for service in lists["services"] ?? [] {
            let id = add("services", name(service), column: 1, tone: .info, status: service.at("spec", "type")?.string ?? "ClusterIP")
            services[name(service)] = id
            guard case .object(let selector)? = service.at("spec", "selector"), !selector.isEmpty else { continue }
            for pod in pods {
                let labels = pod.at("metadata", "labels")
                if selector.allSatisfy({ labels?[$0.key]?.string == $0.value.string }), let podID = podIDs[uid(pod)] { link(id, podID) }
            }
        }
        for ingress in lists["ingresses"] ?? [] {
            let rules = ingress.at("spec", "rules")?.items ?? []
            let hosts = rules.compactMap { $0["host"]?.string }
            let id = add("ingresses", name(ingress), column: 0, tone: .info, status: hosts.isEmpty ? "*" : hosts.joined(separator: ", "))
            var backends: [String] = []
            if let fallback = ingress.at("spec", "defaultBackend", "service", "name")?.string { backends.append(fallback) }
            for rule in rules {
                for path in rule.at("http", "paths")?.items ?? [] {
                    if let service = path.at("backend", "service", "name")?.string, !backends.contains(service) { backends.append(service) }
                }
            }
            for backend in backends {
                link(id, services[backend] ?? add("services", backend, column: 1, tone: .failure, status: "missing"))
            }
        }

        // What the pods read and mount; every pod's CA bundles only add noise.
        let noise: Set<String> = ["configmaps/kube-root-ca.crt", "configmaps/openshift-service-ca.crt"]
        for pod in pods {
            guard let podID = podIDs[uid(pod)] else { continue }
            var used: [(String, String)] = []
            for volume in pod.at("spec", "volumes")?.items ?? [] {
                if let name = volume.at("configMap", "name")?.string { used.append(("configmaps", name)) }
                if let name = volume.at("secret", "secretName")?.string { used.append(("secrets", name)) }
                if let name = volume.at("persistentVolumeClaim", "claimName")?.string { used.append(("persistentvolumeclaims", name)) }
                for source in volume.at("projected", "sources")?.items ?? [] {
                    if let name = source.at("configMap", "name")?.string { used.append(("configmaps", name)) }
                    if let name = source.at("secret", "name")?.string { used.append(("secrets", name)) }
                }
            }
            for container in (pod.at("spec", "containers")?.items ?? []) + (pod.at("spec", "initContainers")?.items ?? []) {
                for from in container["envFrom"]?.items ?? [] {
                    if let name = from.at("configMapRef", "name")?.string { used.append(("configmaps", name)) }
                    if let name = from.at("secretRef", "name")?.string { used.append(("secrets", name)) }
                }
                for variable in container["env"]?.items ?? [] {
                    if let name = variable.at("valueFrom", "configMapKeyRef", "name")?.string { used.append(("configmaps", name)) }
                    if let name = variable.at("valueFrom", "secretKeyRef", "name")?.string { used.append(("secrets", name)) }
                }
            }
            for (kind, name) in used where !noise.contains("\(kind)/\(name)") {
                let title = kind == "configmaps" ? "ConfigMap" : kind == "secrets" ? "Secret" : "Volume Claim"
                link(podID, add(kind, name, column: 5, tone: .muted, status: title))
            }
        }

        return KubeTopology(namespace: namespace, columns: order(Array(nodes.values), edges: edges), edges: edges,
                            truncated: allPods.count > podLimit ? allPods.count : nil)
    }

    /// Columns in an order with few crossing lines: the workloads by name, then each column to the right after the
    /// mean place of what leads to it, then the left columns after the mean place of what they lead to.
    static func order(_ nodes: [Node], edges: [Edge]) -> [[Node]] {
        var columns = (0..<Self.columns.count).map { column in nodes.filter { $0.column == column }.sorted { ($0.kind, $0.name) < ($1.kind, $1.name) } }
        var place: [String: Double] = [:]
        func remember(_ column: Int) {
            for (index, node) in columns[column].enumerated() { place[node.id] = Double(index) }
        }
        func sort(_ column: Int, by neighbours: (String) -> [String]) {
            columns[column] = columns[column].enumerated().sorted { a, b in
                let left = mean(neighbours(a.element.id)) ?? Double.greatestFiniteMagnitude
                let right = mean(neighbours(b.element.id)) ?? Double.greatestFiniteMagnitude
                return left != right ? left < right : a.offset < b.offset
            }.map(\.element)
            remember(column)
        }
        func mean(_ ids: [String]) -> Double? {
            let places = ids.compactMap { place[$0] }
            return places.isEmpty ? nil : places.reduce(0, +) / Double(places.count)
        }
        let into = Dictionary(grouping: edges, by: \.to).mapValues { $0.map(\.from) }
        let out = Dictionary(grouping: edges, by: \.from).mapValues { $0.map(\.to) }
        remember(2)
        for column in 3..<columns.count { sort(column) { into[$0] ?? [] } }
        sort(1) { out[$0] ?? [] }
        sort(0) { out[$0] ?? [] }
        return columns
    }
}

extension KubeClient {
    /// A namespace's topology, its lists read side by side; a kind the user may not list is left out.
    public func topology(namespace: String) async -> KubeTopology {
        await Self.readTopology(namespace: namespace) { path, query in
            try await self.get(path, query: query)
        }
    }

    static func readTopology(namespace: String, get: @escaping @Sendable (String, [String: String]) async throws -> JSONNode) async -> KubeTopology {
        let kinds: [(String, String)] = [
            ("ingresses", "/apis/networking.k8s.io/v1"), ("services", "/api/v1"), ("deployments", "/apis/apps/v1"),
            ("statefulsets", "/apis/apps/v1"), ("daemonsets", "/apis/apps/v1"), ("cronjobs", "/apis/batch/v1"),
            ("replicasets", "/apis/apps/v1"), ("jobs", "/apis/batch/v1"), ("pods", "/api/v1"),
        ]
        return await withTaskGroup(of: (String, Result<[JSONNode], Error>).self) { group in
            for (kind, base) in kinds {
                group.addTask {
                    do {
                        var items: [JSONNode] = []
                        var query = ["limit": "1000"]
                        while true {
                            try Task.checkCancellation()
                            let list = try await get("\(base)/namespaces/\(namespace)/\(kind)", query)
                            guard case .array(let page) = list["items"] else {
                                throw CocoaError(.coderReadCorrupt)
                            }
                            items += page
                            guard let token = list.at("metadata", "continue")?.string, !token.isEmpty else { break }
                            query["continue"] = token
                        }
                        return (kind, .success(items))
                    } catch { return (kind, .failure(error)) }
                }
            }
            var lists: [String: [JSONNode]] = [:]
            var failures: [String: String] = [:]
            for await (kind, result) in group {
                switch result {
                case .success(let items): lists[kind] = items
                case .failure(let error): failures[kind] = error.localizedDescription
                }
            }
            var topology = KubeTopology.build(namespace: namespace, lists: lists)
            topology.failures = failures
            return topology
        }
    }
}
