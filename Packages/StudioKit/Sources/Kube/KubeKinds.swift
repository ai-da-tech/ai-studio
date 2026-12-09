import Databases
import Foundation

/// A kind of object the Kubernetes page lists, where the API keeps it and the columns it's shown with.
public struct KubeKind: Sendable, Hashable, Identifiable {
    public enum Group: String, Sendable, CaseIterable { case workloads, network, config, cluster, custom }

    public let id: String
    public let title: String
    public let group: Group
    /// `/api/v1` or `/apis/<group>/<version>`.
    public let base: String
    public let plural: String
    public let namespaced: Bool
    public let symbol: String
    /// A custom kind's API group, as its definition names it.
    public var apiGroup: String? = nil
    /// A custom kind's columns, from its definition.
    public var printerColumns: [KubePrinterColumn] = []
    public var isCustom: Bool { group == .custom }

    public func path(namespace: String?) -> String {
        if namespaced, let namespace, !namespace.isEmpty { return "\(base)/namespaces/\(namespace)/\(plural)" }
        return "\(base)/\(plural)"
    }

    public func path(of name: String, namespace: String?) -> String {
        path(namespace: namespace) + "/" + name
    }

    public static let pods = KubeKind(id: "pods", title: "Pods", group: .workloads, base: "/api/v1", plural: "pods", namespaced: true, symbol: "shippingbox")
    public static let deployments = KubeKind(id: "deployments", title: "Deployments", group: .workloads, base: "/apis/apps/v1", plural: "deployments", namespaced: true, symbol: "square.stack.3d.up")
    public static let statefulSets = KubeKind(id: "statefulsets", title: "StatefulSets", group: .workloads, base: "/apis/apps/v1", plural: "statefulsets", namespaced: true, symbol: "cylinder.split.1x2")
    public static let daemonSets = KubeKind(id: "daemonsets", title: "DaemonSets", group: .workloads, base: "/apis/apps/v1", plural: "daemonsets", namespaced: true, symbol: "circle.grid.3x3")
    public static let jobs = KubeKind(id: "jobs", title: "Jobs", group: .workloads, base: "/apis/batch/v1", plural: "jobs", namespaced: true, symbol: "checklist")
    public static let cronJobs = KubeKind(id: "cronjobs", title: "CronJobs", group: .workloads, base: "/apis/batch/v1", plural: "cronjobs", namespaced: true, symbol: "clock.arrow.circlepath")
    public static let services = KubeKind(id: "services", title: "Services", group: .network, base: "/api/v1", plural: "services", namespaced: true, symbol: "point.3.connected.trianglepath.dotted")
    public static let ingresses = KubeKind(id: "ingresses", title: "Ingresses", group: .network, base: "/apis/networking.k8s.io/v1", plural: "ingresses", namespaced: true, symbol: "globe")
    public static let configMaps = KubeKind(id: "configmaps", title: "ConfigMaps", group: .config, base: "/api/v1", plural: "configmaps", namespaced: true, symbol: "doc.text")
    public static let secrets = KubeKind(id: "secrets", title: "Secrets", group: .config, base: "/api/v1", plural: "secrets", namespaced: true, symbol: "key")
    public static let volumeClaims = KubeKind(id: "persistentvolumeclaims", title: "Volume Claims", group: .config, base: "/api/v1", plural: "persistentvolumeclaims", namespaced: true, symbol: "externaldrive")
    public static let nodes = KubeKind(id: "nodes", title: "Nodes", group: .cluster, base: "/api/v1", plural: "nodes", namespaced: false, symbol: "server.rack")
    public static let namespaces = KubeKind(id: "namespaces", title: "Namespaces", group: .cluster, base: "/api/v1", plural: "namespaces", namespaced: false, symbol: "square.dashed")
    public static let events = KubeKind(id: "events", title: "Events", group: .cluster, base: "/api/v1", plural: "events", namespaced: true, symbol: "bell")

    public static let all: [KubeKind] = [.pods, .deployments, .statefulSets, .daemonSets, .jobs, .cronJobs, .services, .ingresses,
                                         .configMaps, .secrets, .volumeClaims, .nodes, .namespaces, .events]
}

extension JSONNode {
    /// The object to show: without managedFields; a Secret's values hidden.
    public func shown(secret: Bool = false) -> JSONNode {
        guard case .object(var fields) = self else { return self }
        if let index = fields.firstIndex(where: { $0.key == "metadata" }), case .object(let metadata) = fields[index].value {
            fields[index] = Field(key: "metadata", value: .object(metadata.filter { $0.key != "managedFields" }))
        }
        if secret || self["kind"]?.string == "Secret" {
            fields = fields.map { field in
                guard field.key == "data" || field.key == "stringData", case .object(let values) = field.value else { return field }
                return Field(key: field.key, value: .object(values.map { Field(key: $0.key, value: .string("•••")) }))
            }
        }
        return .object(fields)
    }
}
