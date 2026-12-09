import Databases
import Foundation

/// An object's details as OpenLens shows them beside the list: sections of fields, containers, conditions, labels.
public enum KubeDetailSection: Sendable, Identifiable {
    case fields(String, [KubeField])
    case containers([KubeContainer])
    case conditions([KubeCondition])
    case labels(String, [(key: String, value: String)])
    /// A Secret's keys; their values are read from the cluster only when the user asks to see one.
    case secret([String])

    public var id: String {
        switch self {
        case .secret: "Data"
        case .fields(let title, _), .labels(let title, _): title
        case .containers: "Containers"
        case .conditions: "Conditions"
        }
    }
}

/// One of a Secret's values: text when it reads as UTF-8, otherwise its bytes.
public struct KubeSecretValue: Sendable {
    public let data: Data
    public var text: String? { String(data: data, encoding: .utf8).flatMap { $0.contains("\u{0}") ? nil : $0 } }

    public init(base64: String) {
        data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) ?? Data()
    }
}

extension KubeClient {
    /// A Secret's values as the cluster has them now, for the page to show while the user looks; not kept.
    public func secretValues(_ name: String, namespace: String) async throws -> [String: KubeSecretValue] {
        let secret = try await get(KubeKind.secrets.path(of: name, namespace: namespace))
        var values: [String: KubeSecretValue] = [:]
        for field in secret["data"]?.fields ?? [] { values[field.key] = KubeSecretValue(base64: field.value.string ?? "") }
        return values
    }
}

public struct KubeField: Sendable, Identifiable {
    public let key: String
    public let value: String
    public var tone: KubeTone = .plain
    public var link: KubeLink?
    public var id: String { key }

    init(_ key: String, _ value: String?, tone: KubeTone = .plain, link: KubeLink? = nil) {
        self.key = key
        self.value = value.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        self.tone = tone
        self.link = link
    }
}

public struct KubeContainer: Sendable, Identifiable {
    public let name: String
    public let initial: Bool
    public let image: String
    public let state: String
    public let tone: KubeTone
    public let ready: Bool
    public let restarts: Int
    public let ports: [String]
    public let requests: String
    public let limits: String
    public let lastState: String?
    public let command: String?
    public let mounts: [String]
    public let env: [(name: String, value: String)]
    public var id: String { (initial ? "init:" : "") + name }
}

public struct KubeCondition: Sendable, Identifiable {
    public let type: String
    public let status: String
    public let reason: String
    public let message: String
    public let age: String
    public var id: String { type }
}

extension KubeKind {
    /// The kind as the API names it, for the Overview section.
    var objectKind: String {
        KubeKind.idsByObjectKind.first { $0.value == id }?.key ?? title
    }

    public func details(of object: JSONNode, now: Date = .now) -> [KubeDetailSection] {
        let namespace = object.at("metadata", "namespace")?.string
        var sections: [KubeDetailSection] = []
        var overview = [
            // Items of a list carry neither; the kind's place in the API says the version.
            KubeField("Kind", "\(object["kind"]?.string ?? objectKind) (\(object["apiVersion"]?.string ?? String(base.replacingOccurrences(of: "/apis/", with: "").replacingOccurrences(of: "/api/", with: ""))))"),
            KubeField("Name", object.at("metadata", "name")?.string),
        ]
        if let namespace { overview.append(KubeField("Namespace", namespace, link: KubeLink(kind: "namespaces", name: namespace, namespace: nil))) }
        let created = object.at("metadata", "creationTimestamp")?.string
        overview.append(KubeField("Created", created.map { "\(Self.age($0, now: now)) ago · \($0)" }))
        let owner = Self.ownerCell(object)
        if owner.text != "—" { overview.append(KubeField("Controlled By", owner.help, link: owner.link)) }
        if let deleting = object.at("metadata", "deletionTimestamp")?.string { overview.append(KubeField("Deleting Since", deleting, tone: .warning)) }
        let finalizers = (object.at("metadata", "finalizers")?.items ?? []).compactMap(\.string)
        if !finalizers.isEmpty { overview.append(KubeField("Finalizers", finalizers.joined(separator: ", "))) }
        overview.append(KubeField("UID", object.at("metadata", "uid")?.string))
        sections.append(.fields("Overview", overview))

        switch id {
        case "pods":
            sections.append(.fields("Pod", Self.podFields(object)))
            sections.append(.containers(Self.containers(object)))
            let volumes = Self.volumes(object)
            if !volumes.isEmpty { sections.append(.fields("Volumes", volumes)) }
        case "deployments", "statefulsets", "daemonsets", "jobs":
            sections.append(.fields("Spec", Self.workloadFields(id, object, now: now)))
        case "cronjobs":
            sections.append(.fields("Schedule", [
                KubeField("Schedule", object.at("spec", "schedule")?.string),
                KubeField("Suspended", object.at("spec", "suspend")?.string == "true" ? "Yes" : "No"),
                KubeField("Concurrency", object.at("spec", "concurrencyPolicy")?.string ?? "Allow"),
                KubeField("Last Schedule", object.at("status", "lastScheduleTime")?.string.map { "\(Self.age($0, now: now)) ago" }),
                KubeField("Images", Self.images(object.at("spec", "jobTemplate", "spec", "template"))),
            ]))
        case "services":
            sections.append(.fields("Connection", [
                KubeField("Type", object.at("spec", "type")?.string),
                KubeField("Cluster IP", (object.at("spec", "clusterIPs")?.items ?? []).compactMap(\.string).joined(separator: ", ")),
                KubeField("External", Self.externalAddresses(object)),
                KubeField("Session Affinity", object.at("spec", "sessionAffinity")?.string),
                KubeField("Selector", Self.selector(object.at("spec", "selector"))),
            ]))
            sections.append(.fields("Ports", (object.at("spec", "ports")?.items ?? []).map { port in
                KubeField(port["name"]?.string ?? port["port"]?.string ?? "",
                          "\(port["port"]?.string ?? "")\(port["nodePort"]?.string.map { ":\($0)" } ?? "")/\(port["protocol"]?.string ?? "TCP") → \(port["targetPort"]?.string ?? "")")
            }))
        case "ingresses":
            var rules: [KubeField] = []
            for rule in object.at("spec", "rules")?.items ?? [] {
                for path in rule.at("http", "paths")?.items ?? [] {
                    let service = path.at("backend", "service")
                    let port = service?.at("port", "number")?.string ?? service?.at("port", "name")?.string ?? ""
                    rules.append(KubeField("\(rule["host"]?.string ?? "*")\(path["path"]?.string ?? "/")", "\(service?["name"]?.string ?? ""):\(port)",
                                           link: service?["name"]?.string.map { KubeLink(kind: "services", name: $0, namespace: namespace) }))
                }
            }
            for tls in object.at("spec", "tls")?.items ?? [] {
                let secret = tls["secretName"]?.string
                rules.append(KubeField("TLS \((tls["hosts"]?.items ?? []).compactMap(\.string).joined(separator: ", "))", secret,
                                       link: secret.map { KubeLink(kind: "secrets", name: $0, namespace: namespace) }))
            }
            sections.append(.fields("Rules", rules))
        case "configmaps":
            sections.append(.fields("Data", (object["data"]?.fields ?? []).map { KubeField($0.key, $0.value.string) }
                + (object["binaryData"]?.fields ?? []).map { KubeField($0.key, "binary", tone: .muted) }))
        case "secrets":
            // Values stay hidden until the user shows one; they're never written anywhere.
            sections.append(.secret((object["data"]?.fields ?? []).map(\.key)))
        case "persistentvolumeclaims":
            sections.append(.fields("Claim", [
                KubeField("Status", object.at("status", "phase")?.string),
                KubeField("Volume", object.at("spec", "volumeName")?.string),
                KubeField("Capacity", object.at("status", "capacity", "storage")?.string ?? object.at("spec", "resources", "requests", "storage")?.string),
                KubeField("Access Modes", (object.at("spec", "accessModes")?.items ?? []).compactMap(\.string).joined(separator: ", ")),
                KubeField("Storage Class", object.at("spec", "storageClassName")?.string),
            ]))
        case "nodes":
            let info = object.at("status", "nodeInfo")
            sections.append(.fields("Node", [
                KubeField("Status", Self.nodeStatus(object).0, tone: Self.nodeStatus(object).1),
                KubeField("Roles", Self.nodeRoles(object)),
                KubeField("Internal IP", (object.at("status", "addresses")?.items ?? []).first { $0["type"]?.string == "InternalIP" }?["address"]?.string),
                KubeField("Kubelet", info?["kubeletVersion"]?.string),
                KubeField("OS", "\(info?["osImage"]?.string ?? "") · \(info?["architecture"]?.string ?? "")"),
                KubeField("Kernel", info?["kernelVersion"]?.string),
                KubeField("Runtime", info?["containerRuntimeVersion"]?.string),
            ]))
            func resources(_ field: String) -> String {
                let values = object.at("status", field)
                return ["cpu", "memory", "pods", "ephemeral-storage"].compactMap { key in values?[key]?.string.map { "\(key) \($0)" } }.joined(separator: ", ")
            }
            sections.append(.fields("Resources", [KubeField("Capacity", resources("capacity")), KubeField("Allocatable", resources("allocatable"))]))
        case "events":
            let involved = Self.involvedCell(object)
            sections.append(.fields("Event", [
                KubeField("Type", object["type"]?.string, tone: object["type"]?.string == "Warning" ? .warning : .plain),
                KubeField("Reason", object["reason"]?.string),
                KubeField("Message", object["message"]?.string ?? object["note"]?.string),
                KubeField("Object", involved.text, link: involved.link),
                KubeField("Source", object.at("source", "component")?.string ?? object["reportingComponent"]?.string),
                KubeField("Count", "\(object["count"]?.int ?? 1)"),
                KubeField("Last Seen", "\(Self.age(Self.eventTime(object), now: now)) ago"),
            ]))
        default:
            sections += externalSecretsDetails(object, now: now)
        }
        let conditions = (object.at("status", "conditions")?.items ?? []).map { condition in
            KubeCondition(type: condition["type"]?.string ?? "", status: condition["status"]?.string ?? "", reason: condition["reason"]?.string ?? "",
                          message: condition["message"]?.string ?? "",
                          age: Self.age(condition["lastTransitionTime"]?.string ?? condition["lastHeartbeatTime"]?.string, now: now))
        }
        if !conditions.isEmpty { sections.append(.conditions(conditions)) }
        let labels = (object.at("metadata", "labels")?.fields ?? []).map { (key: $0.key, value: $0.value.string ?? "") }
        if !labels.isEmpty { sections.append(.labels("Labels", labels)) }
        // kubectl's last applied configuration repeats the object; it is left out.
        let annotations = (object.at("metadata", "annotations")?.fields ?? []).filter { $0.key != "kubectl.kubernetes.io/last-applied-configuration" }
            .map { (key: $0.key, value: $0.value.string ?? "") }
        if !annotations.isEmpty { sections.append(.labels("Annotations", annotations)) }
        return sections
    }

    static func podFields(_ pod: JSONNode) -> [KubeField] {
        let status = pod["status"]
        let (text, tone) = podStatus(pod)
        let node = pod.at("spec", "nodeName")?.string
        let ips = (status?["podIPs"]?.items ?? []).compactMap { $0["ip"]?.string }
        var fields = [
            KubeField("Status", text, tone: tone),
            KubeField("Node", node, link: node.map { KubeLink(kind: "nodes", name: $0, namespace: nil) }),
            KubeField("Pod IP", ips.isEmpty ? status?["podIP"]?.string : ips.joined(separator: ", ")),
            KubeField("Host IP", status?["hostIP"]?.string),
            KubeField("QoS Class", status?["qosClass"]?.string),
            KubeField("Service Account", pod.at("spec", "serviceAccountName")?.string ?? "default"),
            KubeField("Restart Policy", pod.at("spec", "restartPolicy")?.string ?? "Always"),
        ]
        if let priority = pod.at("spec", "priorityClassName")?.string { fields.append(KubeField("Priority Class", priority)) }
        if let message = status?["message"]?.string { fields.append(KubeField("Message", message, tone: .warning)) }
        let selector = selector(pod.at("spec", "nodeSelector"))
        if !selector.isEmpty { fields.append(KubeField("Node Selector", selector)) }
        let tolerations = pod.at("spec", "tolerations")?.items.count ?? 0
        if tolerations > 0 { fields.append(KubeField("Tolerations", "\(tolerations)")) }
        return fields
    }

    static func containers(_ pod: JSONNode) -> [KubeContainer] {
        var statuses: [String: JSONNode] = [:]
        for status in (pod.at("status", "initContainerStatuses")?.items ?? []) + (pod.at("status", "containerStatuses")?.items ?? []) {
            if let name = status["name"]?.string { statuses[name] = status }
        }
        func resources(_ container: JSONNode, _ field: String) -> String {
            let values = container.at("resources", field)
            let parts = [values?["cpu"]?.string.map { "CPU \($0)" }, values?["memory"]?.string.map { "Memory \($0)" }].compactMap { $0 }
            return parts.isEmpty ? "—" : parts.joined(separator: ", ")
        }
        func describe(_ container: JSONNode, initial: Bool) -> KubeContainer {
            let name = container["name"]?.string ?? ""
            let status = statuses[name]
            let (state, tone) = containerState(status)
            let last = status?.at("lastState", "terminated")
            let command = ((container["command"]?.items ?? []) + (container["args"]?.items ?? [])).compactMap(\.string).joined(separator: " ")
            return KubeContainer(
                name: name, initial: initial, image: container["image"]?.string ?? "", state: state, tone: tone,
                ready: status?["ready"]?.string == "true", restarts: status?["restartCount"]?.int ?? 0,
                ports: (container["ports"]?.items ?? []).map { "\($0["containerPort"]?.string ?? "")/\($0["protocol"]?.string ?? "TCP")\($0["name"]?.string.map { " (\($0))" } ?? "")" },
                requests: resources(container, "requests"), limits: resources(container, "limits"),
                lastState: last.map { "\($0["reason"]?.string ?? "Terminated") (exit \($0["exitCode"]?.string ?? "?")) \($0["finishedAt"]?.string ?? "")" },
                command: command.isEmpty ? nil : command,
                mounts: (container["volumeMounts"]?.items ?? []).map { mount in
                    "\(mount["mountPath"]?.string ?? "") ← \(mount["name"]?.string ?? "")\(mount["subPath"]?.string.map { "/\($0)" } ?? "")\(mount["readOnly"]?.string == "true" ? " (ro)" : "")"
                },
                env: (container["env"]?.items ?? []).map { variable in
                    (name: variable["name"]?.string ?? "", value: envValue(variable))
                })
        }
        return (pod.at("spec", "initContainers")?.items ?? []).map { describe($0, initial: true) }
            + (pod.at("spec", "containers")?.items ?? []).map { describe($0, initial: false) }
    }

    static func envValue(_ variable: JSONNode) -> String {
        if let value = variable["value"]?.string { return value }
        guard let from = variable["valueFrom"] else { return "" }
        func reference(_ key: String) -> String? {
            guard let ref = from[key] else { return nil }
            let name: String = ref["name"]?.string ?? ""
            let item: String = ref["key"]?.string ?? ""
            return name + ":" + item
        }
        if let secret = reference("secretKeyRef") { return "secret " + secret }
        if let map = reference("configMapKeyRef") { return "configmap " + map }
        if let field = from.at("fieldRef", "fieldPath")?.string { return "field " + field }
        if let resource = from.at("resourceFieldRef", "resource")?.string { return "resource " + resource }
        return ""
    }

    static func volumes(_ pod: JSONNode) -> [KubeField] {
        let namespace = pod.at("metadata", "namespace")?.string
        return (pod.at("spec", "volumes")?.items ?? []).map { volume in
            let name = volume["name"]?.string ?? ""
            if let secret = volume.at("secret", "secretName")?.string {
                return KubeField(name, "Secret \(secret)", link: KubeLink(kind: "secrets", name: secret, namespace: namespace))
            }
            if let map = volume.at("configMap", "name")?.string {
                return KubeField(name, "ConfigMap \(map)", link: KubeLink(kind: "configmaps", name: map, namespace: namespace))
            }
            if let claim = volume.at("persistentVolumeClaim", "claimName")?.string {
                return KubeField(name, "Volume Claim \(claim)", link: KubeLink(kind: "persistentvolumeclaims", name: claim, namespace: namespace))
            }
            return KubeField(name, volume.fields.first { $0.key != "name" }?.key ?? "unknown")
        }
    }

    static func images(_ template: JSONNode?) -> String {
        (template?.at("spec", "containers")?.items ?? []).compactMap { $0["image"]?.string }.joined(separator: ", ")
    }

    static func workloadFields(_ kind: String, _ object: JSONNode, now: Date) -> [KubeField] {
        let status = object["status"]
        func count(_ key: String) -> Int { status?[key]?.int ?? 0 }
        var fields = [
            KubeField("Images", images(object.at("spec", "template"))),
            KubeField("Selector", selector(object.at("spec", "selector", "matchLabels"))),
        ]
        switch kind {
        case "deployments":
            fields += [
                KubeField("Replicas", "\(object.at("spec", "replicas")?.int ?? 1) desired, \(count("updatedReplicas")) updated, \(count("readyReplicas")) ready, \(count("availableReplicas")) available, \(count("unavailableReplicas")) unavailable"),
                KubeField("Strategy", object.at("spec", "strategy", "type")?.string ?? "RollingUpdate"),
            ]
        case "statefulsets":
            fields += [
                KubeField("Replicas", "\(object.at("spec", "replicas")?.int ?? 1) desired, \(count("readyReplicas")) ready, \(count("currentReplicas")) current"),
                KubeField("Service", object.at("spec", "serviceName")?.string),
                KubeField("Update Strategy", object.at("spec", "updateStrategy", "type")?.string ?? "RollingUpdate"),
            ]
        case "daemonsets":
            fields += [
                KubeField("Nodes", "\(count("desiredNumberScheduled")) desired, \(count("currentNumberScheduled")) scheduled, \(count("numberReady")) ready, \(count("numberMisscheduled")) misscheduled"),
                KubeField("Update Strategy", object.at("spec", "updateStrategy", "type")?.string ?? "RollingUpdate"),
            ]
        case "jobs":
            fields += [
                KubeField("Completions", "\(count("succeeded"))/\(object.at("spec", "completions")?.int ?? 1) succeeded, \(count("failed")) failed, \(count("active")) active"),
                KubeField("Parallelism", "\(object.at("spec", "parallelism")?.int ?? 1)"),
                KubeField("Backoff Limit", "\(object.at("spec", "backoffLimit")?.int ?? 6)"),
            ]
            if let start = status?["startTime"]?.string { fields.append(KubeField("Started", "\(age(start, now: now)) ago")) }
            if let end = status?["completionTime"]?.string { fields.append(KubeField("Completed", "\(age(end, now: now)) ago")) }
        default:
            break
        }
        return fields
    }
}
