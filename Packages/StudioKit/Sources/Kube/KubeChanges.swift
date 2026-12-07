import Databases
import Foundation

/// What a pod or node uses now, as the metrics server reports it (`kubectl top`).
public struct KubeUsage: Sendable, Equatable {
    public var millicores: Double
    public var bytes: Double

    public init(millicores: Double, bytes: Double) {
        self.millicores = millicores
        self.bytes = bytes
    }

    /// CPU as kubectl top writes it: 3m, 250m, 1250m.
    public var cpu: String { "\(Int(millicores.rounded()))m" }

    /// Memory in binary units: 900Ki, 123Mi, 2Gi.
    public var memory: String { Self.binary(bytes) }

    static func binary(_ bytes: Double) -> String {
        if bytes >= 0x1p30 { return String(format: "%.1fGi", bytes / 0x1p30).replacingOccurrences(of: ".0Gi", with: "Gi") }
        if bytes >= 0x1p20 { return "\(Int((bytes / 0x1p20).rounded()))Mi" }
        if bytes >= 1024 { return "\(Int((bytes / 1024).rounded()))Ki" }
        return "\(Int(bytes))"
    }

    /// A Kubernetes quantity — `250m`, `1`, `1500u`, `123456789n` of CPU; `128974848`, `129e6`, `123Mi`, `1G` of memory —
    /// as a plain number of its base unit (cores, bytes).
    public static func quantity(_ text: String) -> Double? {
        let suffixes: [(String, Double)] = [
            ("Ki", 1024), ("Mi", 0x1p20), ("Gi", 0x1p30), ("Ti", 0x1p40), ("Pi", 0x1p50), ("Ei", 0x1p60),
            ("n", 1e-9), ("u", 1e-6), ("m", 1e-3), ("k", 1e3), ("M", 1e6), ("G", 1e9), ("T", 1e12), ("P", 1e15), ("E", 1e18),
        ]
        let text = text.trimmingCharacters(in: .whitespaces)
        for (suffix, factor) in suffixes where text.hasSuffix(suffix) {
            return Double(text.dropLast(suffix.count)).map { $0 * factor }
        }
        return Double(text)
    }
}

extension KubeKind {
    /// Whether the metrics server reports this kind.
    public var hasUsage: Bool { self == .pods || self == .nodes }

    /// Whether the page can scale it.
    public var scales: Bool { self == .deployments || self == .statefulSets }

    /// Whether the page can restart it as `kubectl rollout restart` does.
    public var restarts: Bool { self == .deployments || self == .statefulSets || self == .daemonSets }

    /// The rows with what each uses appended — CPU and memory, and for a node its share of what it can give.
    public func rows(_ rows: [KubeRow], with usage: [String: KubeUsage]) -> [KubeRow] {
        rows.map { row in
            let key = "\(row.namespace ?? "")/\(row.name)"
            guard let used = usage[key] else { return KubeRow(id: row.id, name: row.name, namespace: row.namespace, cells: row.cells + ["", ""], tone: row.tone, object: row.object) }
            var cpu = used.cpu
            var memory = used.memory
            if self == .nodes, let allocatable = row.object.at("status", "allocatable") {
                if let cores = allocatable["cpu"]?.string.flatMap(KubeUsage.quantity), cores > 0 { cpu += " (\(Int((used.millicores / 10 / cores).rounded()))%)" }
                if let bytes = allocatable["memory"]?.string.flatMap(KubeUsage.quantity), bytes > 0 { memory += " (\(Int((used.bytes * 100 / bytes).rounded()))%)" }
            }
            return KubeRow(id: row.id, name: row.name, namespace: row.namespace, cells: row.cells + [cpu, memory], tone: row.tone, object: row.object)
        }
    }

    /// What a metrics list says each object uses, keyed `namespace/name` (`/name` for nodes); a pod's containers summed.
    public static func usage(of list: JSONNode) -> [String: KubeUsage] {
        var usage: [String: KubeUsage] = [:]
        for item in list["items"]?.items ?? [] {
            guard let name = item.at("metadata", "name")?.string else { continue }
            let parts = item["containers"]?.items.compactMap { $0["usage"] } ?? item["usage"].map { [$0] } ?? []
            var total = KubeUsage(millicores: 0, bytes: 0)
            for part in parts {
                total.millicores += (part["cpu"]?.string.flatMap(KubeUsage.quantity) ?? 0) * 1000
                total.bytes += part["memory"]?.string.flatMap(KubeUsage.quantity) ?? 0
            }
            usage["\(item.at("metadata", "namespace")?.string ?? "")/\(name)"] = total
        }
        return usage
    }
}

extension KubeClient {
    /// What the pods (in `namespace`, or all) or the nodes use now; nil when the cluster has no metrics server.
    public func usage(_ kind: KubeKind, namespace: String?) async -> [String: KubeUsage]? {
        guard kind.hasUsage else { return nil }
        let path = namespace.map { "/apis/metrics.k8s.io/v1beta1/namespaces/\($0)/\(kind.plural)" } ?? "/apis/metrics.k8s.io/v1beta1/\(kind.plural)"
        guard let list = try? await get(path) else { return nil }
        return KubeKind.usage(of: list)
    }

    /// Sets the replicas of a Deployment or StatefulSet through its scale subresource, as `kubectl scale` does.
    /// With `dryRun` the API server checks the change and keeps nothing.
    public func scale(_ kind: KubeKind, name: String, namespace: String, replicas: Int, dryRun: Bool = false) async throws {
        let patch = #"{"spec":{"replicas":\#(replicas)}}"#
        _ = try await change("PATCH", kind.path(of: name, namespace: namespace) + "/scale", query: dryRun ? ["dryRun": "All"] : [:],
                             body: Data(patch.utf8), type: "application/merge-patch+json")
    }

    /// Replaces the pods of a Deployment, StatefulSet or DaemonSet one by one, as `kubectl rollout restart` does: by
    /// stamping its pod template with the time.
    public func restart(_ kind: KubeKind, name: String, namespace: String, at date: Date = .now, dryRun: Bool = false) async throws {
        let stamp = date.formatted(.iso8601)
        let patch = #"{"spec":{"template":{"metadata":{"annotations":{"kubectl.kubernetes.io/restartedAt":"\#(stamp)"}}}}}"#
        _ = try await change("PATCH", kind.path(of: name, namespace: namespace), query: dryRun ? ["dryRun": "All"] : [:],
                             body: Data(patch.utf8), type: "application/strategic-merge-patch+json")
    }

    /// Deletes a pod, as `kubectl delete pod` does; its owner, if any, starts another.
    public func deletePod(_ name: String, namespace: String, dryRun: Bool = false) async throws {
        _ = try await change("DELETE", KubeKind.pods.path(of: name, namespace: namespace), query: dryRun ? ["dryRun": "All"] : [:],
                             body: Data(), type: "application/json")
    }
}
