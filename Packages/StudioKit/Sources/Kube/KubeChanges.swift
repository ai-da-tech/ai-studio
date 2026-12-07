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

    /// CPU as kubectl top writes it: 3m, 250m.
    public var cpu: String { Self.cores(millicores / 1000) }

    /// Memory in binary units: 900Ki, 39.4Mi, 2.1Gi.
    public var memory: String { Self.binary(bytes) }

    /// Cores as OpenLens writes them: 1m … 999m, then 1.25, 12.5.
    public static func cores(_ cores: Double) -> String {
        guard cores.isFinite, cores > 0 else { return "0" }
        if cores < 1 { return "\(max(1, Int((cores * 1000).rounded())))m" }
        if cores >= 10 { return String(format: "%.1f", cores) }
        var text = String(format: "%.2f", cores)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// Bytes in binary units, one decimal under 100: 512B, 39.4Mi, 693Gi.
    public static func binary(_ bytes: Double) -> String {
        guard bytes.isFinite, bytes > 0 else { return "0" }
        let units = ["B", "Ki", "Mi", "Gi", "Ti", "Pi"]
        var value = bytes
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return (value >= 100 || unit == 0 ? String(format: "%.0f", value) : String(format: "%.1f", value)) + units[unit]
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
