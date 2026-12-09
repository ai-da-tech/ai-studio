import Databases
import Foundation

/// How a cell or a row looks: as OpenLens colours them.
public enum KubeTone: Sendable, Hashable { case plain, ok, warning, failure, muted, info }

/// Another object a cell points at: a pod's owner, its node, an event's object.
public struct KubeLink: Sendable, Hashable {
    public let kind: String
    public let name: String
    public let namespace: String?

    public init(kind: String, name: String, namespace: String?) {
        self.kind = kind
        self.name = name
        self.namespace = namespace
    }
}

/// One container of a pod, as a small square coloured by its state.
public struct KubeDot: Sendable, Hashable {
    public let tone: KubeTone
    public let help: String
}

/// What a column sorts by: a number where there is one, else the text.
public enum KubeSortKey: Sendable, Comparable {
    case number(Double)
    case text(String)

    public static func < (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case (.number(let x), .number(let y)): x < y
        case (.text(let x), .text(let y)): x.localizedStandardCompare(y) == .orderedAscending
        case (.number, .text): true
        case (.text, .number): false
        }
    }
}

/// A cell of a table: its text, and what makes it more than text — a tone, a badge, a bar, container squares, a link.
public struct KubeCell: Sendable {
    public var text: String
    public var tone: KubeTone = .plain
    public var sort: KubeSortKey
    /// A share of a limit or of what a node can give, drawn as a bar.
    public var ratio: Double?
    public var dots: [KubeDot] = []
    public var link: KubeLink?
    public var badge = false
    public var help: String?

    public init(_ text: String, tone: KubeTone = .plain, sort: KubeSortKey? = nil) {
        self.text = text
        self.tone = tone
        self.sort = sort ?? .text(text)
    }

    static let empty = KubeCell("—", tone: .muted, sort: .text(""))

    static func text(_ value: String?, tone: KubeTone = .plain) -> KubeCell {
        guard let value, !value.isEmpty else { return .empty }
        return KubeCell(value, tone: tone)
    }

    static func number(_ value: Double, _ shown: String? = nil, tone: KubeTone = .plain) -> KubeCell {
        KubeCell(shown ?? String(Int(value)), tone: tone, sort: .number(value))
    }

    static func badge(_ value: String, _ tone: KubeTone) -> KubeCell {
        var cell = KubeCell(value, tone: tone)
        cell.badge = true
        return cell
    }
}

public struct KubeColumn: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    /// Numbers and bars line up on the right.
    public let trailing: Bool

    init(_ id: String, _ title: String, trailing: Bool = false) {
        self.id = id
        self.title = title
        self.trailing = trailing
    }
}

/// An object as a row of its kind's table.
public struct KubeRow: Sendable, Identifiable {
    public typealias Tone = KubeTone

    public let id: String
    public let name: String
    public let namespace: String?
    public let cells: [KubeCell]
    public let tone: Tone
    public let object: JSONNode
    /// What search looks through: every cell and the labels.
    public let searchText: String
}

/// What the metrics server says the pods and nodes use, and how many pods each node runs.
public struct KubeUsageContext: Sendable {
    public var pods: [String: KubeUsage]?
    public var nodes: [String: KubeUsage]?
    public var podsPerNode: [String: Int]?

    public init(pods: [String: KubeUsage]? = nil, nodes: [String: KubeUsage]? = nil, podsPerNode: [String: Int]? = nil) {
        self.pods = pods
        self.nodes = nodes
        self.podsPerNode = podsPerNode
    }
}

// MARK: Columns

private struct Spec {
    let column: KubeColumn
    let cell: (JSONNode) -> KubeCell
}

extension KubeKind {
    public var columns: [KubeColumn] { specs(KubeUsageContext()).map(\.column) }

    /// The rows of a list the API server answered, newest events first, the rest by namespace and name.
    public func rows(of list: JSONNode, usage: KubeUsageContext = KubeUsageContext(), now: Date = .now) -> [KubeRow] {
        rows(list["items"]?.items ?? [], usage: usage, now: now)
    }

    public func rows(_ objects: [JSONNode], usage: KubeUsageContext = KubeUsageContext(), now: Date = .now) -> [KubeRow] {
        let specs = specs(usage, now: now)
        let rows = objects.map { row($0, specs: specs) }
        if id == "events" {
            return rows.sorted { Self.eventTime($0.object) > Self.eventTime($1.object) }
        }
        return rows.sorted { ($0.namespace ?? "", $0.name) < ($1.namespace ?? "", $1.name) }
    }

    private func row(_ object: JSONNode, specs: [Spec]) -> KubeRow {
        let name = object.at("metadata", "name")?.string ?? ""
        let namespace = object.at("metadata", "namespace")?.string
        let cells = specs.map { $0.cell(object) }
        let tone: KubeTone = switch id {
        case "pods": Self.podStatus(object).1
        case "deployments", "statefulsets", "daemonsets", "jobs": Self.workloadHealth(object, kind: id).tone
        case "nodes": Self.nodeStatus(object).1
        case "events": object["type"]?.string == "Warning" ? .warning : .plain
        default: .plain
        }
        let labels = (object.at("metadata", "labels")?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }
        let uid = object.at("metadata", "uid")?.string ?? "\(namespace ?? "")/\(name)"
        // A Secret's values are never kept, so never shown.
        return KubeRow(id: uid, name: name, namespace: namespace, cells: cells, tone: tone,
                       object: id == "secrets" ? object.shown(secret: true) : object,
                       searchText: (cells.map(\.text) + labels).joined(separator: " ").lowercased())
    }

    private func specs(_ usage: KubeUsageContext, now: Date = .now) -> [Spec] {
        let name = Spec(column: KubeColumn("name", "Name")) { KubeCell($0.at("metadata", "name")?.string ?? "") }
        let namespace = Spec(column: KubeColumn("namespace", "Namespace")) { .text($0.at("metadata", "namespace")?.string) }
        let age = Spec(column: KubeColumn("age", "Age", trailing: true)) { object in
            let stamp = object.at("metadata", "creationTimestamp")?.string
            return KubeCell(Self.age(stamp, now: now), sort: .number(-(stamp.flatMap { try? Date($0, strategy: .iso8601) }?.timeIntervalSince1970 ?? 0)))
        }
        let owner = Spec(column: KubeColumn("owner", "Controlled By")) { Self.ownerCell($0) }
        func workloadPods(_ kind: String) -> Spec {
            Spec(column: KubeColumn("pods", "Pods")) { object in
                let health = Self.workloadHealth(object, kind: kind)
                return KubeCell("\(health.ready)/\(health.desired)", tone: health.tone,
                                sort: .number(health.desired > 0 ? Double(health.ready) / Double(health.desired) : 1))
            }
        }
        func number(_ id: String, _ title: String, _ value: @escaping (JSONNode) -> Int) -> Spec {
            Spec(column: KubeColumn(id, title, trailing: true)) { .number(Double(value($0))) }
        }
        let head = namespaced ? [name, namespace] : [name]
        switch id {
        case "pods":
            return head + [
                Spec(column: KubeColumn("containers", "Containers")) { object in
                    let dots = Self.containerDots(object)
                    var cell = KubeCell("", sort: .number(Double(dots.count)))
                    cell.dots = dots
                    return cell
                },
                Spec(column: KubeColumn("cpu", "CPU", trailing: true)) { Self.podUsageCell($0, usage.pods, cpu: true) },
                Spec(column: KubeColumn("memory", "Memory", trailing: true)) { Self.podUsageCell($0, usage.pods, cpu: false) },
                Spec(column: KubeColumn("restarts", "Restarts", trailing: true)) { object in
                    let restarts = (object.at("status", "containerStatuses")?.items ?? []).reduce(0) { $0 + ($1["restartCount"]?.int ?? 0) }
                    return .number(Double(restarts), tone: restarts > 0 ? .warning : .plain)
                },
                owner,
                Spec(column: KubeColumn("node", "Node")) { object in
                    guard let node = object.at("spec", "nodeName")?.string, !node.isEmpty else { return .empty }
                    var cell = KubeCell(node)
                    cell.link = KubeLink(kind: "nodes", name: node, namespace: nil)
                    return cell
                },
                Spec(column: KubeColumn("qos", "QoS")) { .text($0.at("status", "qosClass")?.string) },
                age,
                Spec(column: KubeColumn("status", "Status")) { object in
                    let (text, tone) = Self.podStatus(object)
                    return .badge(text, tone)
                },
            ]
        case "nodes":
            func usageCell(_ object: JSONNode, cpu: Bool) -> KubeCell {
                let node = object.at("metadata", "name")?.string ?? ""
                guard let used = usage.nodes?["/\(node)"],
                      let total = object.at("status", "allocatable", cpu ? "cpu" : "memory")?.string.flatMap(KubeUsage.quantity), total > 0
                else { return .empty }
                let amount = cpu ? used.millicores / 1000 : used.bytes
                return Self.ratioCell(amount, of: total, what: "allocatable", cpu: cpu, sort: amount / total)
            }
            return [
                name,
                Spec(column: KubeColumn("cpu", "CPU", trailing: true)) { usageCell($0, cpu: true) },
                Spec(column: KubeColumn("memory", "Memory", trailing: true)) { usageCell($0, cpu: false) },
                Spec(column: KubeColumn("pods", "Pods", trailing: true)) { object in
                    let capacity = object.at("status", "allocatable", "pods")?.string ?? ""
                    guard let count = usage.podsPerNode?[object.at("metadata", "name")?.string ?? ""] else { return .text(capacity) }
                    return .number(Double(count), "\(count)/\(capacity)")
                },
                Spec(column: KubeColumn("roles", "Roles")) { .text(Self.nodeRoles($0)) },
                Spec(column: KubeColumn("version", "Version")) { .text($0.at("status", "nodeInfo", "kubeletVersion")?.string) },
                Spec(column: KubeColumn("ip", "Internal IP")) { object in
                    .text((object.at("status", "addresses")?.items ?? []).first { $0["type"]?.string == "InternalIP" }?["address"]?.string)
                },
                Spec(column: KubeColumn("taints", "Taints", trailing: true)) { object in
                    let taints = object.at("spec", "taints")?.items ?? []
                    var cell = KubeCell.number(Double(taints.count))
                    cell.help = taints.map { "\($0["key"]?.string ?? "")=\($0["value"]?.string ?? ""):\($0["effect"]?.string ?? "")" }.joined(separator: "\n")
                    return cell
                },
                age,
                Spec(column: KubeColumn("status", "Conditions")) { object in
                    let (text, tone) = Self.nodeStatus(object)
                    return .badge(text, tone)
                },
            ]
        case "deployments":
            return head + [
                workloadPods(id),
                number("replicas", "Replicas") { $0.at("spec", "replicas")?.int ?? 1 },
                number("updated", "Up-to-date") { $0.at("status", "updatedReplicas")?.int ?? 0 },
                number("available", "Available") { $0.at("status", "availableReplicas")?.int ?? 0 },
                age,
                Spec(column: KubeColumn("conditions", "Conditions")) { object in
                    let conditions = object.at("status", "conditions")?.items ?? []
                    let active = conditions.filter { $0["status"]?.string == "True" }.compactMap { $0["type"]?.string }
                    let bad = conditions.contains {
                        ($0["type"]?.string == "Available" && $0["status"]?.string != "True") || ($0["type"]?.string == "ReplicaFailure" && $0["status"]?.string == "True")
                    }
                    return .text(active.joined(separator: " "), tone: bad ? .failure : active.isEmpty ? .muted : .ok)
                },
            ]
        case "statefulsets":
            return head + [
                workloadPods(id),
                number("replicas", "Replicas") { $0.at("spec", "replicas")?.int ?? 1 },
                Spec(column: KubeColumn("service", "Service")) { .text($0.at("spec", "serviceName")?.string) },
                age,
            ]
        case "daemonsets":
            return head + [
                workloadPods(id),
                Spec(column: KubeColumn("nodeSelector", "Node Selector")) { .text(Self.selector($0.at("spec", "template", "spec", "nodeSelector"))) },
                age,
            ]
        case "jobs":
            return head + [
                workloadPods(id),
                Spec(column: KubeColumn("duration", "Duration", trailing: true)) { object in
                    guard let start = object.at("status", "startTime")?.string.flatMap({ try? Date($0, strategy: .iso8601) }) else { return .empty }
                    let end = object.at("status", "completionTime")?.string.flatMap { try? Date($0, strategy: .iso8601) } ?? now
                    return .number(end.timeIntervalSince(start), Self.age(since: start, now: end))
                },
                owner,
                age,
                Spec(column: KubeColumn("status", "Status")) { object in
                    let conditions = object.at("status", "conditions")?.items ?? []
                    func holds(_ type: String) -> Bool { conditions.contains { $0["type"]?.string == type && $0["status"]?.string == "True" } }
                    if holds("Failed") { return .badge("Failed", .failure) }
                    if holds("Complete") { return .badge("Complete", .muted) }
                    if object.at("spec", "suspend")?.string == "true" { return .badge("Suspended", .muted) }
                    return .badge("Running", .ok)
                },
            ]
        case "cronjobs":
            return head + [
                Spec(column: KubeColumn("schedule", "Schedule")) { .text($0.at("spec", "schedule")?.string) },
                Spec(column: KubeColumn("suspend", "Suspend")) { object in
                    object.at("spec", "suspend")?.string == "true" ? .badge("Suspended", .warning) : .text("False", tone: .muted)
                },
                number("active", "Active") { $0.at("status", "active")?.items.count ?? 0 },
                Spec(column: KubeColumn("lastSchedule", "Last Schedule", trailing: true)) { object in
                    let stamp = object.at("status", "lastScheduleTime")?.string
                    guard let stamp else { return .empty }
                    return KubeCell(Self.age(stamp, now: now), sort: .number(-((try? Date(stamp, strategy: .iso8601))?.timeIntervalSince1970 ?? 0)))
                },
                age,
            ]
        case "services":
            return head + [
                Spec(column: KubeColumn("type", "Type")) { .text($0.at("spec", "type")?.string) },
                Spec(column: KubeColumn("clusterIP", "Cluster IP")) { .text($0.at("spec", "clusterIP")?.string) },
                Spec(column: KubeColumn("ports", "Ports")) { object in
                    .text((object.at("spec", "ports")?.items ?? []).map { port in
                        "\(port["port"]?.string ?? "")\(port["nodePort"]?.string.map { ":\($0)" } ?? "")/\(port["protocol"]?.string ?? "TCP")"
                    }.joined(separator: ", "))
                },
                Spec(column: KubeColumn("external", "External IP")) { .text(Self.externalAddresses($0)) },
                Spec(column: KubeColumn("selector", "Selector")) { .text(Self.selector($0.at("spec", "selector"))) },
                age,
            ]
        case "ingresses":
            return head + [
                Spec(column: KubeColumn("class", "Class")) { object in
                    .text(object.at("spec", "ingressClassName")?.string ?? object.at("metadata", "annotations", "kubernetes.io/ingress.class")?.string)
                },
                Spec(column: KubeColumn("rules", "Rules")) { object in
                    .text((object.at("spec", "rules")?.items ?? []).flatMap { rule -> [String] in
                        let host = rule["host"]?.string ?? "*"
                        let paths = rule.at("http", "paths")?.items ?? []
                        if paths.isEmpty { return ["\(host)/"] }
                        return paths.map { path in
                            let service = path.at("backend", "service")
                            let port = service?.at("port", "number")?.string ?? service?.at("port", "name")?.string
                            return "\(host)\(path["path"]?.string ?? "/") → \(service?["name"]?.string ?? "")\(port.map { ":\($0)" } ?? "")"
                        }
                    }.joined(separator: ", "))
                },
                Spec(column: KubeColumn("address", "Load Balancer")) { .text(Self.externalAddresses($0)) },
                age,
            ]
        case "configmaps":
            return head + [Spec(column: KubeColumn("keys", "Keys")) { Self.keysCell($0["data"], $0["binaryData"]) }, age]
        case "secrets":
            return head + [
                Spec(column: KubeColumn("type", "Type")) { .text($0["type"]?.string) },
                Spec(column: KubeColumn("keys", "Keys")) { Self.keysCell($0["data"], nil) },
                age,
            ]
        case "persistentvolumeclaims":
            return head + [
                Spec(column: KubeColumn("status", "Status")) { object in
                    let phase = object.at("status", "phase")?.string ?? "Unknown"
                    return .badge(phase, phase == "Bound" ? .ok : phase == "Lost" ? .failure : .warning)
                },
                Spec(column: KubeColumn("volume", "Volume")) { .text($0.at("spec", "volumeName")?.string) },
                Spec(column: KubeColumn("capacity", "Capacity", trailing: true)) { object in
                    let quantity = object.at("status", "capacity", "storage")?.string ?? object.at("spec", "resources", "requests", "storage")?.string
                    guard let quantity else { return .empty }
                    return KubeCell(quantity, sort: .number(KubeUsage.quantity(quantity) ?? 0))
                },
                Spec(column: KubeColumn("access", "Access Modes")) { .text(($0.at("spec", "accessModes")?.items ?? []).compactMap(\.string).joined(separator: ", ")) },
                Spec(column: KubeColumn("storageClass", "Storage Class")) { .text($0.at("spec", "storageClassName")?.string) },
                age,
            ]
        case "namespaces":
            return [
                name,
                Spec(column: KubeColumn("labels", "Labels")) { .text(Self.selector($0.at("metadata", "labels"))) },
                age,
                Spec(column: KubeColumn("status", "Status")) { object in
                    let phase = object.at("status", "phase")?.string ?? "Active"
                    return .badge(phase, phase == "Terminating" ? .warning : .ok)
                },
            ]
        case "events":
            return [
                Spec(column: KubeColumn("type", "Type")) { object in
                    let type = object["type"]?.string ?? "Normal"
                    return .badge(type, type == "Warning" ? .warning : .muted)
                },
                Spec(column: KubeColumn("reason", "Reason")) { .text($0["reason"]?.string) },
                Spec(column: KubeColumn("message", "Message")) { object in
                    var cell = KubeCell.text((object["message"]?.string ?? object["note"]?.string)?.replacingOccurrences(of: "\n", with: " "))
                    cell.help = object["message"]?.string
                    return cell
                },
                namespace,
                Spec(column: KubeColumn("object", "Involved Object")) { Self.involvedCell($0) },
                Spec(column: KubeColumn("source", "Source")) { .text($0.at("source", "component")?.string ?? $0["reportingComponent"]?.string) },
                number("count", "Count") { $0["count"]?.int ?? $0.at("series", "count")?.int ?? 1 },
                Spec(column: KubeColumn("lastSeen", "Last Seen", trailing: true)) { object in
                    let stamp = Self.eventTime(object)
                    return KubeCell(Self.age(stamp, now: now), sort: .number(-((try? Date(stamp, strategy: .iso8601))?.timeIntervalSince1970 ?? 0)))
                },
            ]
        default:
            // A custom kind's own columns, as kubectl get shows them; Age where its definition puts it.
            let shown = printerColumns.filter { $0.priority == 0 }
            guard !shown.isEmpty else { return head + [age] }
            var specs = head
            for (index, column) in shown.enumerated() {
                if column.jsonPath.trimmingCharacters(in: .whitespaces) == ".metadata.creationTimestamp" {
                    specs.append(age)
                    continue
                }
                specs.append(Spec(column: KubeColumn("custom\(index)", column.name, trailing: ["integer", "number", "date"].contains(column.type))) { object in
                    guard let value = KubeJSONPath.value(column.jsonPath, in: object), !value.isEmpty else { return .empty }
                    var cell: KubeCell
                    switch column.type {
                    case "integer", "number":
                        cell = Double(value).map { .number($0, value) } ?? KubeCell(value)
                    case "date":
                        cell = KubeCell(Self.age(value, now: now), sort: .number(-((try? Date(value, strategy: .iso8601))?.timeIntervalSince1970 ?? 0)))
                    default:
                        cell = KubeCell(value, tone: Self.conditionTone(value))
                    }
                    cell.help = column.description
                    return cell
                })
            }
            if !shown.contains(where: { $0.jsonPath.trimmingCharacters(in: .whitespaces) == ".metadata.creationTimestamp" }) { specs.append(age) }
            return specs
        }
    }

    /// A custom column's True, False or Unknown, as a condition's status is coloured.
    static func conditionTone(_ value: String) -> KubeTone {
        switch value {
        case "True": .ok
        case "False": .failure
        case "Unknown": .warning
        default: .plain
        }
    }
}

// MARK: Cells and statuses

extension KubeKind {
    /// Kind ids by the `kind` an owner reference or an event names.
    static let idsByObjectKind: [String: String] = [
        "Pod": "pods", "Deployment": "deployments", "StatefulSet": "statefulsets", "DaemonSet": "daemonsets", "Job": "jobs",
        "CronJob": "cronjobs", "Service": "services", "Ingress": "ingresses", "ConfigMap": "configmaps", "Secret": "secrets",
        "PersistentVolumeClaim": "persistentvolumeclaims", "Node": "nodes", "Namespace": "namespaces",
        // External Secrets Operator's, when the cluster has them: a synced Secret's owner is its ExternalSecret.
        "ExternalSecret": KubeExternalSecret.kindID, "SecretStore": KubeSecretStore.kindID, "ClusterSecretStore": KubeSecretStore.clusterKindID,
    ]

    static func ownerCell(_ object: JSONNode) -> KubeCell {
        let owners = object.at("metadata", "ownerReferences")?.items ?? []
        guard let owner = owners.first(where: { $0["controller"]?.string == "true" }) ?? owners.first,
              let kind = owner["kind"]?.string, let name = owner["name"]?.string
        else { return .empty }
        var cell = KubeCell(kind)
        cell.help = "\(kind)/\(name)"
        // A ReplicaSet isn't listed here; its Deployment is, by the name without the template hash.
        if kind == "ReplicaSet", let dash = name.lastIndex(of: "-") {
            cell.link = KubeLink(kind: "deployments", name: String(name[..<dash]), namespace: object.at("metadata", "namespace")?.string)
        } else if let id = idsByObjectKind[kind] {
            cell.link = KubeLink(kind: id, name: name, namespace: object.at("metadata", "namespace")?.string)
        }
        return cell
    }

    static func involvedCell(_ event: JSONNode) -> KubeCell {
        let involved = event["involvedObject"] ?? event["regarding"]
        let kind = involved?["kind"]?.string ?? ""
        let name = involved?["name"]?.string ?? ""
        var cell = KubeCell("\(kind)/\(name)")
        if let id = idsByObjectKind[kind], !name.isEmpty {
            cell.link = KubeLink(kind: id, name: name, namespace: involved?["namespace"]?.string)
        }
        return cell
    }

    static func eventTime(_ event: JSONNode) -> String {
        event["lastTimestamp"]?.string ?? event["eventTime"]?.string ?? event.at("series", "lastObservedTime")?.string
            ?? event["firstTimestamp"]?.string ?? event.at("metadata", "creationTimestamp")?.string ?? ""
    }

    static func keysCell(_ data: JSONNode?, _ binary: JSONNode?) -> KubeCell {
        let keys = (data?.fields ?? []).map(\.key) + (binary?.fields ?? []).map(\.key)
        var cell = keys.isEmpty ? KubeCell.empty : KubeCell(keys.joined(separator: ", "), sort: .number(Double(keys.count)))
        cell.help = keys.joined(separator: "\n")
        return cell
    }

    static func selector(_ labels: JSONNode?) -> String {
        (labels?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }.joined(separator: ",")
    }

    static func externalAddresses(_ object: JSONNode) -> String {
        let ingress = (object.at("status", "loadBalancer", "ingress")?.items ?? []).compactMap { $0["ip"]?.string ?? $0["hostname"]?.string }
        let external = (object.at("spec", "externalIPs")?.items ?? []).compactMap(\.string)
        let all = ingress + external
        if all.isEmpty, object.at("spec", "type")?.string == "ExternalName" { return object.at("spec", "externalName")?.string ?? "" }
        return all.joined(separator: ", ")
    }

    /// Used of a total as text with its share, a bar, and a tone that turns at 75% and 90%.
    static func ratioCell(_ used: Double, of total: Double, what: String, cpu: Bool, sort: Double) -> KubeCell {
        let ratio = used / total
        let shown = cpu ? KubeUsage.cores(used) : KubeUsage.binary(used)
        var cell = KubeCell("\(shown) (\(Int((ratio * 100).rounded()))%)", tone: ratio > 0.9 ? .failure : ratio > 0.75 ? .warning : .ok, sort: .number(sort))
        cell.ratio = ratio
        cell.help = "\(shown) of \(cpu ? KubeUsage.cores(total) : KubeUsage.binary(total)) \(what)"
        return cell
    }

    /// A pod's total of a resource, only when every container sets it; otherwise the pod is unbounded.
    static func podResource(_ pod: JSONNode, _ field: String, cpu: Bool) -> Double {
        let key = cpu ? "cpu" : "memory"
        if let podLevel = pod.at("spec", "resources", field, key)?.string.flatMap(KubeUsage.quantity), podLevel > 0 { return podLevel }
        let containers = pod.at("spec", "containers")?.items ?? []
        let amounts = containers.map { $0.at("resources", field, key)?.string.flatMap(KubeUsage.quantity) }
        guard !amounts.isEmpty, amounts.allSatisfy({ $0 != nil }) else { return 0 }
        return amounts.reduce(0) { $0 + ($1 ?? 0) }
    }

    /// A pod's usage as a share of its limit, or of its request, sorted by the amount used.
    static func podUsageCell(_ pod: JSONNode, _ usage: [String: KubeUsage]?, cpu: Bool) -> KubeCell {
        let key = "\(pod.at("metadata", "namespace")?.string ?? "")/\(pod.at("metadata", "name")?.string ?? "")"
        guard let used = usage?[key] else { return .empty }
        let amount = cpu ? used.millicores / 1000 : used.bytes
        let limit = podResource(pod, "limits", cpu: cpu)
        if limit > 0 { return ratioCell(amount, of: limit, what: "limit", cpu: cpu, sort: amount) }
        let request = podResource(pod, "requests", cpu: cpu)
        if request > 0 { return ratioCell(amount, of: request, what: "requested", cpu: cpu, sort: amount) }
        let shown = cpu ? KubeUsage.cores(amount) : KubeUsage.binary(amount)
        var cell = KubeCell.number(amount, shown)
        cell.help = "\(shown), no requests or limits set"
        return cell
    }

    static func containerState(_ status: JSONNode?) -> (String, KubeTone) {
        guard let status else { return ("Waiting", .warning) }
        if status.at("state", "running") != nil {
            return status["ready"]?.string == "true" ? ("Running", .ok) : ("Running (not ready)", .warning)
        }
        if let waiting = status.at("state", "waiting") {
            let reason = waiting["reason"]?.string ?? "Waiting"
            return (reason, reasonTone(reason))
        }
        if let terminated = status.at("state", "terminated") {
            let text = terminated["reason"]?.string ?? "ExitCode:\(terminated["exitCode"]?.string ?? "")"
            return (text, terminated["exitCode"]?.int == 0 ? .muted : .failure)
        }
        return ("Unknown", .warning)
    }

    static func containerDots(_ pod: JSONNode) -> [KubeDot] {
        var statuses: [String: JSONNode] = [:]
        for status in (pod.at("status", "initContainerStatuses")?.items ?? []) + (pod.at("status", "containerStatuses")?.items ?? []) {
            if let name = status["name"]?.string { statuses[name] = status }
        }
        let initial = (pod.at("spec", "initContainers")?.items ?? []).compactMap { $0["name"]?.string }.map { name in
            let (text, tone) = containerState(statuses[name])
            return KubeDot(tone: tone, help: "\(name) (init): \(text)")
        }
        let main = (pod.at("spec", "containers")?.items ?? []).compactMap { $0["name"]?.string }.map { name in
            let (text, tone) = containerState(statuses[name])
            return KubeDot(tone: tone, help: "\(name): \(text)")
        }
        return initial + main
    }

    static let failureReasons: Set = ["CrashLoopBackOff", "Error", "ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError",
                                      "CreateContainerError", "RunContainerError", "OOMKilled", "Failed", "Evicted", "ContainerStatusUnknown", "Unknown",
                                      "NodeLost", "DeadlineExceeded", "BackoffLimitExceeded"]

    static func reasonTone(_ reason: String) -> KubeTone {
        if failureReasons.contains(reason) || reason.hasPrefix("Init:Error") || reason.hasPrefix("Init:CrashLoop") || reason.hasPrefix("Signal:") || reason.hasPrefix("ExitCode:") {
            return .failure
        }
        if reason == "Running" { return .ok }
        if reason == "Completed" || reason == "Succeeded" { return .muted }
        return .warning
    }

    public static func nodeReady(_ node: JSONNode) -> Bool {
        (node.at("status", "conditions")?.items ?? []).contains { $0["type"]?.string == "Ready" && $0["status"]?.string == "True" }
    }

    static func nodeStatus(_ node: JSONNode) -> (String, KubeTone) {
        var parts = [nodeReady(node) ? "Ready" : "NotReady"]
        if node.at("spec", "unschedulable")?.string == "true" { parts.append("SchedulingDisabled") }
        for condition in node.at("status", "conditions")?.items ?? [] where condition["type"]?.string != "Ready" && condition["status"]?.string == "True" {
            parts.append(condition["type"]?.string ?? "")
        }
        return (parts.joined(separator: ", "), !nodeReady(node) ? .failure : parts.count > 1 ? .warning : .ok)
    }

    static func nodeRoles(_ node: JSONNode) -> String {
        let roles = (node.at("metadata", "labels")?.fields ?? []).compactMap { field -> String? in
            field.key.hasPrefix("node-role.kubernetes.io/") ? String(field.key.dropFirst("node-role.kubernetes.io/".count)) : nil
        }.filter { !$0.isEmpty }
        return roles.isEmpty ? "<none>" : roles.joined(separator: ", ")
    }

    /// Ready against desired replicas of a workload, and how that looks.
    public static func workloadHealth(_ object: JSONNode, kind: String) -> (ready: Int, desired: Int, tone: KubeTone) {
        let status = object["status"]
        var ready = 0
        var desired = 0
        switch kind {
        case "deployments", "statefulsets", "replicasets":
            desired = object.at("spec", "replicas")?.int ?? 1
            ready = status?["readyReplicas"]?.int ?? 0
        case "daemonsets":
            desired = status?["desiredNumberScheduled"]?.int ?? 0
            ready = status?["numberReady"]?.int ?? 0
        case "jobs":
            desired = object.at("spec", "completions")?.int ?? 1
            ready = status?["succeeded"]?.int ?? 0
            if (status?["conditions"]?.items ?? []).contains(where: { $0["type"]?.string == "Failed" && $0["status"]?.string == "True" }) {
                return (ready, desired, .failure)
            }
            return (ready, desired, ready >= desired ? .muted : (status?["active"]?.int ?? 0) > 0 ? .ok : .warning)
        default:
            return (0, 0, .muted)
        }
        return (ready, desired, desired == 0 ? .muted : ready >= desired ? .ok : ready == 0 ? .failure : .warning)
    }

    /// The pod's STATUS as kubectl shows it.
    public static func podStatus(_ pod: JSONNode) -> (String, KubeTone) {
        let status = pod["status"]
        var reason = status?["reason"]?.string ?? status?["phase"]?.string ?? "Unknown"
        var initializing = false
        let initCount = pod.at("spec", "initContainers")?.items.count ?? 0
        for (index, container) in (status?["initContainerStatuses"]?.items ?? []).enumerated() where !initializing {
            let terminated = container.at("state", "terminated")
            if let terminated, terminated["exitCode"]?.int == 0 { continue }
            if container["started"]?.string == "true", container.at("state", "running") != nil { continue }
            initializing = true
            if let terminated {
                reason = terminated["reason"].flatMap(\.string).map { "Init:\($0)" }
                    ?? terminated["signal"]?.string.map { "Init:Signal:\($0)" } ?? "Init:ExitCode:\(terminated["exitCode"]?.string ?? "")"
            } else if let waiting = container.at("state", "waiting", "reason")?.string, waiting != "PodInitializing" {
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
        var tone = reasonTone(reason)
        if reason == "Running" { tone = containers.allSatisfy { $0["ready"]?.string == "true" } ? .ok : .warning }
        if reason == "Terminating" { tone = .muted }
        return (reason, tone)
    }

    /// How long ago, as kubectl writes it: 45s, 5m30s, 3h12m, 4d6h, 2y40d.
    public static func age(_ timestamp: String?, now: Date) -> String {
        guard let timestamp, let date = try? Date(timestamp, strategy: .iso8601) else { return "—" }
        return age(since: date, now: now)
    }

    static func age(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        let minutes = seconds / 60, hours = minutes / 60, days = hours / 24, years = days / 365
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<600: return seconds % 60 == 0 ? "\(minutes)m" : "\(minutes)m\(seconds % 60)s"
        case ..<3600: return "\(minutes)m"
        case ..<(3600 * 8): return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h\(minutes % 60)m"
        case ..<86400: return "\(hours)h"
        case ..<(86400 * 8): return hours % 24 == 0 ? "\(days)d" : "\(days)d\(hours % 24)h"
        case ..<(86400 * 365): return "\(days)d"
        default: return days % 365 == 0 ? "\(years)y" : "\(years)y\(days % 365)d"
        }
    }
}
