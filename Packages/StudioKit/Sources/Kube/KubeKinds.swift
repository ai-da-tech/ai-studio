import Databases
import Foundation

/// A kind of object the Kubernetes page lists, where the API keeps it and the columns it's shown with.
public struct KubeKind: Sendable, Hashable, Identifiable {
    public enum Group: String, Sendable, CaseIterable { case workloads, network, config, cluster }

    public let id: String
    public let title: String
    public let group: Group
    /// `/api/v1` or `/apis/<group>/<version>`.
    public let base: String
    public let plural: String
    public let namespaced: Bool
    public let symbol: String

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

/// An object as a row of its kind's table.
public struct KubeRow: Sendable, Identifiable {
    public enum Tone: Sendable { case ok, warning, failure, muted }

    public let id: String
    public let name: String
    public let namespace: String?
    public let cells: [String]
    public let tone: Tone
    public let object: JSONNode
}

extension KubeKind {
    public var columns: [String] {
        let head = namespaced ? ["Name", "Namespace"] : ["Name"]
        let rest: [String] = switch id {
        case "pods": ["Ready", "Status", "Restarts", "Node", "Age"]
        case "deployments": ["Ready", "Up-to-date", "Available", "Age"]
        case "statefulsets": ["Ready", "Age"]
        case "daemonsets": ["Desired", "Current", "Ready", "Age"]
        case "jobs": ["Completions", "Status", "Age"]
        case "cronjobs": ["Schedule", "Suspended", "Last run", "Age"]
        case "services": ["Type", "Cluster IP", "Ports", "Age"]
        case "ingresses": ["Hosts", "Address", "Age"]
        case "configmaps": ["Keys", "Age"]
        case "secrets": ["Type", "Keys", "Age"]
        case "persistentvolumeclaims": ["Status", "Volume", "Capacity", "Age"]
        case "nodes": ["Status", "Roles", "Version", "Age"]
        case "namespaces": ["Status", "Age"]
        case "events": ["Type", "Reason", "Object", "Message", "Count", "Last seen"]
        default: ["Age"]
        }
        return head + rest
    }

    /// The rows of a list the API server answered, newest events first, the rest by namespace and name.
    public func rows(of list: JSONNode, now: Date = .now) -> [KubeRow] {
        let rows = list["items"]?.items.map { row($0, now: now) } ?? []
        if id == "events" { return rows }
        return rows.sorted { ($0.namespace ?? "", $0.name) < ($1.namespace ?? "", $1.name) }
    }

    func row(_ object: JSONNode, now: Date) -> KubeRow {
        let name = object.at("metadata", "name")?.string ?? ""
        let namespace = object.at("metadata", "namespace")?.string
        let age = Self.age(object.at("metadata", "creationTimestamp")?.string, now: now)
        let status = object["status"]
        let spec = object["spec"]
        var tone = KubeRow.Tone.ok
        let rest: [String]
        switch id {
        case "pods":
            let containers = status?["containerStatuses"]?.items ?? []
            let ready = containers.filter { $0["ready"]?.string == "true" }.count
            let restarts = containers.reduce(0) { $0 + ($1["restartCount"]?.int ?? 0) }
            let (text, podTone) = Self.podStatus(object)
            tone = podTone
            rest = ["\(ready)/\(max(containers.count, spec?["containers"]?.items.count ?? 0))", text, "\(restarts)", spec?["nodeName"]?.string ?? "", age]
        case "deployments":
            let wanted = spec?["replicas"]?.int ?? 0
            let ready = status?["readyReplicas"]?.int ?? 0
            tone = ready < wanted ? .warning : .ok
            rest = ["\(ready)/\(wanted)", "\(status?["updatedReplicas"]?.int ?? 0)", "\(status?["availableReplicas"]?.int ?? 0)", age]
        case "statefulsets":
            let wanted = spec?["replicas"]?.int ?? 0
            let ready = status?["readyReplicas"]?.int ?? 0
            tone = ready < wanted ? .warning : .ok
            rest = ["\(ready)/\(wanted)", age]
        case "daemonsets":
            let desired = status?["desiredNumberScheduled"]?.int ?? 0
            let ready = status?["numberReady"]?.int ?? 0
            tone = ready < desired ? .warning : .ok
            rest = ["\(desired)", "\(status?["currentNumberScheduled"]?.int ?? 0)", "\(ready)", age]
        case "jobs":
            let succeeded = status?["succeeded"]?.int ?? 0
            let failed = status?["failed"]?.int ?? 0
            let conditions = status?["conditions"]?.items ?? []
            let state = conditions.first { $0["status"]?.string == "True" }?["type"]?.string ?? ((status?["active"]?.int ?? 0) > 0 ? "Running" : "")
            tone = state == "Failed" ? .failure : state == "Complete" ? .muted : failed > 0 ? .warning : .ok
            rest = ["\(succeeded)/\(spec?["completions"]?.int ?? 1)", state, age]
        case "cronjobs":
            let suspended = spec?["suspend"]?.string == "true"
            tone = suspended ? .muted : .ok
            rest = [spec?["schedule"]?.string ?? "", suspended ? "Yes" : "", Self.age(status?["lastScheduleTime"]?.string, now: now), age]
        case "services":
            let ports = (spec?["ports"]?.items ?? []).map { port -> String in
                let number = port["port"]?.string ?? ""
                let node = port["nodePort"]?.string.map { ":\($0)" } ?? ""
                return "\(number)\(node)/\(port["protocol"]?.string ?? "TCP")"
            }
            rest = [spec?["type"]?.string ?? "", spec?["clusterIP"]?.string ?? "", ports.joined(separator: ", "), age]
        case "ingresses":
            let hosts = (spec?["rules"]?.items ?? []).compactMap { $0["host"]?.string }
            let addresses = (status?.at("loadBalancer", "ingress")?.items ?? []).compactMap { $0["ip"]?.string ?? $0["hostname"]?.string }
            rest = [hosts.joined(separator: ", "), addresses.joined(separator: ", "), age]
        case "configmaps":
            rest = ["\((object["data"]?.fields.count ?? 0) + (object["binaryData"]?.fields.count ?? 0))", age]
        case "secrets":
            rest = [object["type"]?.string ?? "", "\(object["data"]?.fields.count ?? 0)", age]
        case "persistentvolumeclaims":
            let phase = status?["phase"]?.string ?? ""
            tone = phase == "Bound" ? .ok : phase == "Lost" ? .failure : .warning
            rest = [phase, spec?["volumeName"]?.string ?? "", status?.at("capacity", "storage")?.string ?? "", age]
        case "nodes":
            let ready = (status?["conditions"]?.items ?? []).first { $0["type"]?.string == "Ready" }?["status"]?.string == "True"
            let unschedulable = spec?["unschedulable"]?.string == "true"
            tone = !ready ? .failure : unschedulable ? .warning : .ok
            let roles = (object.at("metadata", "labels")?.fields ?? []).compactMap { field -> String? in
                field.key.hasPrefix("node-role.kubernetes.io/") ? String(field.key.dropFirst("node-role.kubernetes.io/".count)) : nil
            }
            rest = [(ready ? "Ready" : "NotReady") + (unschedulable ? ", SchedulingDisabled" : ""), roles.joined(separator: ", "),
                    status?.at("nodeInfo", "kubeletVersion")?.string ?? "", age]
        case "namespaces":
            let phase = status?["phase"]?.string ?? ""
            tone = phase == "Active" ? .ok : .muted
            rest = [phase, age]
        case "events":
            let type = object["type"]?.string ?? ""
            tone = type == "Warning" ? .warning : .ok
            let involved = object["involvedObject"]
            let last = object["lastTimestamp"]?.string ?? object["eventTime"]?.string ?? object.at("metadata", "creationTimestamp")?.string
            rest = [type, object["reason"]?.string ?? "", "\(involved?["kind"]?.string ?? "")/\(involved?["name"]?.string ?? "")",
                    (object["message"]?.string ?? "").replacingOccurrences(of: "\n", with: " "), "\(object["count"]?.int ?? 1)", Self.age(last, now: now)]
        default:
            rest = [age]
        }
        let uid = object.at("metadata", "uid")?.string ?? "\(namespace ?? "")/\(name)"
        // A Secret's values are never kept, so never shown.
        return KubeRow(id: uid, name: name, namespace: namespace, cells: (namespaced ? [name, namespace ?? ""] : [name]) + rest, tone: tone,
                       object: id == "secrets" ? object.shown(secret: true) : object)
    }

    /// The pod's STATUS as kubectl shows it.
    static func podStatus(_ pod: JSONNode) -> (String, KubeRow.Tone) {
        let status = pod["status"]
        var reason = status?["reason"]?.string ?? status?["phase"]?.string ?? "Unknown"
        var initializing = false
        let initCount = pod.at("spec", "initContainers")?.items.count ?? 0
        for (index, container) in (status?["initContainerStatuses"]?.items ?? []).enumerated() where !initializing {
            let terminated = container.at("state", "terminated")
            let waiting = container.at("state", "waiting")
            if let terminated, terminated["exitCode"]?.int == 0 { continue }
            if container["started"]?.string == "true", container.at("state", "running") != nil { continue }
            initializing = true
            if let terminated {
                reason = terminated["reason"].flatMap(\.string).map { "Init:\($0)" } ?? "Init:ExitCode:\(terminated["exitCode"]?.string ?? "")"
            } else if let waiting = waiting?["reason"]?.string, waiting != "PodInitializing" {
                reason = "Init:\(waiting)"
            } else {
                reason = "Init:\(index)/\(initCount)"
            }
        }
        let containers = status?["containerStatuses"]?.items ?? []
        if !initializing {
            var running = false
            for container in containers.reversed() {
                if let waiting = container.at("state", "waiting", "reason")?.string {
                    reason = waiting
                } else if let terminated = container.at("state", "terminated") {
                    reason = terminated["reason"]?.string ?? terminated["signal"]?.string.map { "Signal:\($0)" } ?? "ExitCode:\(terminated["exitCode"]?.string ?? "")"
                } else if container["ready"]?.string == "true", container.at("state", "running") != nil {
                    running = true
                }
            }
            if reason == "Completed", running { reason = "Running" }
        }
        if pod.at("metadata", "deletionTimestamp") != nil { reason = status?["reason"]?.string == "NodeLost" ? "Unknown" : "Terminating" }
        let failures: Set = ["CrashLoopBackOff", "Error", "ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError",
                             "CreateContainerError", "RunContainerError", "OOMKilled", "Failed", "Evicted", "ContainerStatusUnknown", "Unknown",
                             "NodeLost", "DeadlineExceeded", "BackoffLimitExceeded"]
        let tone: KubeRow.Tone =
            if reason == "Terminating" || reason == "Completed" || reason == "Succeeded" { .muted }
            else if failures.contains(reason) || reason.hasPrefix("Init:Error") || reason.hasPrefix("Init:CrashLoop") || reason.hasPrefix("Signal:") || reason.hasPrefix("ExitCode:") { .failure }
            else if reason == "Running" { containers.allSatisfy { $0["ready"]?.string == "true" } ? .ok : .warning }
            else { .warning }
        return (reason, tone)
    }

    /// How long ago, as kubectl writes it: 45s, 12m, 5h, 3d, 2y.
    public static func age(_ timestamp: String?, now: Date) -> String {
        guard let timestamp, let date = try? Date(timestamp, strategy: .iso8601) else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        case ..<(86400 * 365): return "\(seconds / 86400)d"
        default: return "\(seconds / (86400 * 365))y"
        }
    }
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
