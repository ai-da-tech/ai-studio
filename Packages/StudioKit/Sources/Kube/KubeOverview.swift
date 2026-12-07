import Databases
import Foundation

/// A cluster's overview, as OpenLens's Cluster page has it: nodes, pod capacity, CPU and memory against what the nodes
/// give, the health of each kind of workload, recent warnings. Each part is filled as its lists arrive, so the page
/// shows what it has instead of waiting for the largest list.
public struct KubeOverview: Sendable {
    /// One resource: what is used now, what pods ask for and are limited to, what nodes can give.
    public struct Resource: Sendable, Equatable {
        public var usage: Double?
        public var requests: Double?
        public var limits: Double?
        public var allocatable: Double = 0
        public var capacity: Double = 0
    }

    public struct Workload: Sendable, Identifiable, Equatable {
        public let kind: String
        public let title: String
        public var total = 0
        public var ok = 0
        public var warning = 0
        public var failure = 0
        public var id: String { kind }
    }

    public struct Warning: Sendable, Identifiable {
        public let id: String
        public let reason: String
        public let message: String
        public let object: KubeCell
        public let count: Int
        public let time: String
    }

    public var nodes: (total: Int, ready: Int)?
    public var pods: (running: Int, allocatable: Int)?
    public var cpu = Resource()
    public var memory = Resource()
    /// Pods, Deployments, StatefulSets, DaemonSets, Jobs, CronJobs; nil until read.
    public var workloads: [String: Workload] = [:]
    public var warnings: [Warning]?
    /// Whether usage comes from a metrics server; false when the cluster has none.
    public var metricsAvailable: Bool?

    public init() {}

    public static let workloadKinds: [KubeKind] = [.pods, .deployments, .statefulSets, .daemonSets, .jobs, .cronJobs]

    /// What the nodes give and, without a namespace, what they use.
    public mutating func take(nodes items: [JSONNode], usage: [String: KubeUsage]?, namespaced: Bool) {
        nodes = (items.count, items.filter(KubeKind.nodeReady).count)
        func total(_ field: String, _ key: String) -> Double {
            items.reduce(0) { $0 + ($1.at("status", field, key)?.string.flatMap(KubeUsage.quantity) ?? 0) }
        }
        cpu.allocatable = total("allocatable", "cpu")
        cpu.capacity = total("capacity", "cpu")
        memory.allocatable = total("allocatable", "memory")
        memory.capacity = total("capacity", "memory")
        let allocatablePods = Int(total("allocatable", "pods"))
        pods = (pods?.running ?? 0, allocatablePods)
        if !namespaced {
            metricsAvailable = usage != nil
            cpu.usage = usage.map { $0.values.reduce(0) { $0 + $1.millicores / 1000 } }
            memory.usage = usage.map { $0.values.reduce(0) { $0 + $1.bytes } }
        }
    }

    /// The pods: how many run, what they ask for and are limited to, their health; with a namespace, what they use.
    public mutating func take(pods items: [JSONNode], usage: [String: KubeUsage]?, namespaced: Bool) {
        let active = items.filter { !["Succeeded", "Failed"].contains($0.at("status", "phase")?.string ?? "") }
        pods = (active.count, pods?.allocatable ?? 0)
        func sum(_ field: String, _ key: String) -> Double {
            active.reduce(0) { total, pod in
                total + (pod.at("spec", "containers")?.items ?? []).reduce(0) { $0 + ($1.at("resources", field, key)?.string.flatMap(KubeUsage.quantity) ?? 0) }
            }
        }
        cpu.requests = sum("requests", "cpu")
        cpu.limits = sum("limits", "cpu")
        memory.requests = sum("requests", "memory")
        memory.limits = sum("limits", "memory")
        var health = Workload(kind: "pods", title: "Pods", total: items.count)
        for pod in items {
            switch KubeKind.podStatus(pod).1 {
            case .ok, .muted, .plain, .info: health.ok += 1
            case .warning: health.warning += 1
            case .failure: health.failure += 1
            }
        }
        workloads["pods"] = health
        if namespaced {
            metricsAvailable = usage != nil
            cpu.usage = usage.map { $0.values.reduce(0) { $0 + $1.millicores / 1000 } }
            memory.usage = usage.map { $0.values.reduce(0) { $0 + $1.bytes } }
        }
    }

    /// The health of one kind of workload.
    public mutating func take(_ kind: KubeKind, items: [JSONNode]) {
        var health = Workload(kind: kind.id, title: kind.title, total: items.count)
        for item in items {
            let tone: KubeTone = kind == .cronJobs ? (item.at("spec", "suspend")?.string == "true" ? .warning : .ok)
                : KubeKind.workloadHealth(item, kind: kind.id).tone
            switch tone {
            case .failure: health.failure += 1
            case .warning: health.warning += 1
            default: health.ok += 1
            }
        }
        workloads[kind.id] = health
    }

    /// The newest warning events, at most 50.
    public mutating func take(warnings events: [JSONNode], now: Date = .now) {
        warnings = events.sorted { KubeKind.eventTime($0) > KubeKind.eventTime($1) }.prefix(50).map { event in
            Warning(id: event.at("metadata", "uid")?.string ?? UUID().uuidString, reason: event["reason"]?.string ?? "",
                    message: (event["message"]?.string ?? event["note"]?.string ?? "").replacingOccurrences(of: "\n", with: " "),
                    object: KubeKind.involvedCell(event), count: event["count"]?.int ?? event.at("series", "count")?.int ?? 1,
                    time: KubeKind.age(KubeKind.eventTime(event), now: now))
        }
    }
}

extension KubeClient {
    /// Every object of a kind in `namespace` (or everywhere), read in pages of 500.
    public func all(_ kind: KubeKind, namespace: String?) async throws -> [JSONNode] {
        var items: [JSONNode] = []
        var token = ""
        repeat {
            var query = ["limit": "500"]
            if !token.isEmpty { query["continue"] = token }
            let list = try await get(kind.path(namespace: namespace), query: query)
            items += list["items"]?.items ?? []
            token = list.at("metadata", "continue")?.string ?? ""
        } while !token.isEmpty && !Task.isCancelled
        return items
    }

    /// Warning events in `namespace` (or everywhere), the API server's newest pages.
    public func warnings(namespace: String?) async throws -> [JSONNode] {
        try await get(KubeKind.events.path(namespace: namespace), query: ["fieldSelector": "type=Warning", "limit": "500"])["items"]?.items ?? []
    }
}
