import Databases
import Foundation

/// A cluster's health, checked as the user's kuberneties extension checks it, only by reading: the control plane,
/// the nodes, the core services (metrics, DNS, storage, ingress), the workloads, and API versions Helm releases use
/// that are removed. Each finding names the list it is about, for the page to open.
public struct KubeDoctorCheck: Sendable, Identifiable, Equatable {
    public enum Status: Int, Sendable, Comparable {
        case ok, info, warning, failure
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Group: String, Sendable, CaseIterable {
        case controlPlane = "Control plane", nodes = "Nodes", services = "Core services", workloads = "Workloads", apis = "API usage"
    }

    public let id: String
    public let group: Group
    public let title: String
    public let status: Status
    public let detail: String
    /// What it found, one line each.
    public var items: [String] = []
    /// The kind whose list shows them.
    public var kind: String?
}

/// Kubernetes API versions that are removed, as the extension lists them.
enum KubeRemovedAPIs {
    struct Entry { let apiVersion: String; let kind: String; let removedIn: Int; let replacement: String }

    static let all: [Entry] = [
        .init(apiVersion: "extensions/v1beta1", kind: "Ingress", removedIn: 22, replacement: "networking.k8s.io/v1"),
        .init(apiVersion: "networking.k8s.io/v1beta1", kind: "Ingress", removedIn: 22, replacement: "networking.k8s.io/v1"),
        .init(apiVersion: "extensions/v1beta1", kind: "Deployment", removedIn: 16, replacement: "apps/v1"),
        .init(apiVersion: "apps/v1beta2", kind: "Deployment", removedIn: 16, replacement: "apps/v1"),
        .init(apiVersion: "extensions/v1beta1", kind: "DaemonSet", removedIn: 16, replacement: "apps/v1"),
        .init(apiVersion: "apiextensions.k8s.io/v1beta1", kind: "CustomResourceDefinition", removedIn: 22, replacement: "apiextensions.k8s.io/v1"),
        .init(apiVersion: "rbac.authorization.k8s.io/v1beta1", kind: "ClusterRole", removedIn: 22, replacement: "rbac.authorization.k8s.io/v1"),
        .init(apiVersion: "rbac.authorization.k8s.io/v1beta1", kind: "ClusterRoleBinding", removedIn: 22, replacement: "rbac.authorization.k8s.io/v1"),
        .init(apiVersion: "rbac.authorization.k8s.io/v1beta1", kind: "Role", removedIn: 22, replacement: "rbac.authorization.k8s.io/v1"),
        .init(apiVersion: "rbac.authorization.k8s.io/v1beta1", kind: "RoleBinding", removedIn: 22, replacement: "rbac.authorization.k8s.io/v1"),
        .init(apiVersion: "admissionregistration.k8s.io/v1beta1", kind: "MutatingWebhookConfiguration", removedIn: 22, replacement: "admissionregistration.k8s.io/v1"),
        .init(apiVersion: "admissionregistration.k8s.io/v1beta1", kind: "ValidatingWebhookConfiguration", removedIn: 22, replacement: "admissionregistration.k8s.io/v1"),
        .init(apiVersion: "batch/v1beta1", kind: "CronJob", removedIn: 25, replacement: "batch/v1"),
        .init(apiVersion: "policy/v1beta1", kind: "PodDisruptionBudget", removedIn: 25, replacement: "policy/v1"),
        .init(apiVersion: "policy/v1beta1", kind: "PodSecurityPolicy", removedIn: 25, replacement: "Pod Security Admission"),
        .init(apiVersion: "autoscaling/v2beta1", kind: "HorizontalPodAutoscaler", removedIn: 25, replacement: "autoscaling/v2"),
        .init(apiVersion: "autoscaling/v2beta2", kind: "HorizontalPodAutoscaler", removedIn: 26, replacement: "autoscaling/v2"),
        .init(apiVersion: "discovery.k8s.io/v1beta1", kind: "EndpointSlice", removedIn: 25, replacement: "discovery.k8s.io/v1"),
        .init(apiVersion: "storage.k8s.io/v1beta1", kind: "CSIStorageCapacity", removedIn: 27, replacement: "storage.k8s.io/v1"),
        .init(apiVersion: "flowcontrol.apiserver.k8s.io/v1beta2", kind: "FlowSchema", removedIn: 29, replacement: "flowcontrol.apiserver.k8s.io/v1"),
        .init(apiVersion: "flowcontrol.apiserver.k8s.io/v1beta3", kind: "FlowSchema", removedIn: 32, replacement: "flowcontrol.apiserver.k8s.io/v1"),
    ]

    /// The removed (or soon removed: up to two versions on) APIs a manifest's documents use.
    static func found(in manifest: String, source: String, clusterMinor: Int) -> [(entry: Entry, source: String)] {
        var found: [(Entry, String)] = []
        for document in manifest.components(separatedBy: "\n---") {
            let lines = document.split(separator: "\n")
            func top(_ key: String) -> String? {
                lines.first { $0.hasPrefix(key + ":") }.map { $0.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces) }
            }
            guard let version = top("apiVersion"), let kind = top("kind"),
                  let entry = all.first(where: { $0.apiVersion == version && $0.kind == kind }), entry.removedIn <= clusterMinor + 2 else { continue }
            found.append((entry, source))
        }
        return found
    }
}

public enum KubeDoctor {
    /// The minor of `v1.33.1+k3s1`.
    static func minor(_ version: String?) -> Int? {
        guard let version else { return nil }
        let parts = version.drop { !$0.isNumber }.split(separator: ".")
        return parts.count > 1 ? Int(parts[1].prefix { $0.isNumber }) : nil
    }

    /// The newest stable Kubernetes, as dl.k8s.io names it; nil offline.
    static func latestStableMinor() async -> Int? {
        guard let url = URL(string: "https://dl.k8s.io/release/stable.txt") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("AI Studio", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return minor(String(decoding: data, as: UTF8.self))
    }

    public static func run(_ client: KubeClient, now: Date = .now) async -> [KubeDoctorCheck] {
        func items(_ path: String, query: [String: String] = [:]) async -> [JSONNode] {
            (try? await client.get(path, query: query))?["items"]?.items ?? []
        }
        async let version = try? client.version()
        async let stable = latestStableMinor()
        async let nodeList = items(KubeKind.nodes.path(namespace: nil))
        async let podList = items(KubeKind.pods.path(namespace: nil))
        async let storageList = items("/apis/storage.k8s.io/v1/storageclasses")
        async let ingressList = items("/apis/networking.k8s.io/v1/ingressclasses")
        async let systemDeployments = items(KubeKind.deployments.path(namespace: "kube-system"))
        async let warningList = items(KubeKind.events.path(namespace: nil), query: ["fieldSelector": "type=Warning"])
        async let budgetList = items("/apis/policy/v1/poddisruptionbudgets")
        async let metricsService = try? client.get("/apis/apiregistration.k8s.io/v1/apiservices/v1beta1.metrics.k8s.io")
        async let releaseList = try? client.helmReleases(namespace: nil)
        let (serverVersion, newest, nodes, pods, storageClasses, ingressClasses, deployments, warnings, budgets, metrics, releases) =
            await (version, stable, nodeList, podList, storageList, ingressList, systemDeployments, warningList, budgetList, metricsService, releaseList)

        var checks: [KubeDoctorCheck] = []
        let clusterMinor = minor(serverVersion)

        // Control plane
        if let serverVersion {
            checks.append(.init(id: "api", group: .controlPlane, title: "API server", status: .ok,
                                detail: String(localized: "Reachable at \(client.context.server.absoluteString), Kubernetes \(serverVersion).")))
        } else {
            checks.append(.init(id: "api", group: .controlPlane, title: "API server", status: .failure,
                                detail: String(localized: "\(client.context.server.absoluteString) doesn't answer.")))
        }
        if let newest, let clusterMinor {
            let behind = newest - clusterMinor
            checks.append(.init(id: "version", group: .controlPlane, title: "Kubernetes version support", status: behind >= 3 ? .warning : .ok,
                                detail: behind >= 3
                                    ? String(localized: "1.\(clusterMinor) is \(behind) minor versions behind the latest 1.\(newest); upstream supports the last three. Plan an upgrade.")
                                    : String(localized: "1.\(clusterMinor) is within the upstream support window (latest 1.\(newest)).")))
        }

        // Nodes
        let notReady = nodes.filter { !KubeKind.nodeReady($0) }
        let pressure = nodes.flatMap { node in
            (node.at("status", "conditions")?.items ?? []).filter { $0["type"]?.string != "Ready" && $0["status"]?.string == "True" }
                .map { "\(node.at("metadata", "name")?.string ?? ""): \($0["type"]?.string ?? "")" }
        }
        let cordoned = nodes.filter { $0.at("spec", "unschedulable") == .bool(true) }.compactMap { $0.at("metadata", "name")?.string }
        var nodeDetail = String(localized: "\(nodes.count - notReady.count)/\(nodes.count) nodes ready")
        if !pressure.isEmpty { nodeDetail += String(localized: ", \(pressure.count) under pressure") }
        if !cordoned.isEmpty { nodeDetail += String(localized: ", \(cordoned.count) cordoned") }
        checks.append(.init(id: "nodes", group: .nodes, title: "Node health", status: !notReady.isEmpty ? .failure : !pressure.isEmpty ? .warning : .ok,
                            detail: nodeDetail + ".",
                            items: notReady.compactMap { $0.at("metadata", "name")?.string.map { "\($0): NotReady" } } + pressure + cordoned.map { "\($0): SchedulingDisabled" },
                            kind: "nodes"))
        let skewed = nodes.filter { node in
            guard let clusterMinor, let kubelet = minor(node.at("status", "nodeInfo", "kubeletVersion")?.string) else { return false }
            return kubelet > clusterMinor || clusterMinor - kubelet > 3
        }
        checks.append(.init(id: "skew", group: .nodes, title: "Kubelet version skew", status: skewed.isEmpty ? .ok : .warning,
                            detail: skewed.isEmpty ? String(localized: "All kubelets are within the supported skew.")
                                : String(localized: "Some kubelets are newer than the API server or more than three minors older."),
                            items: skewed.map { "\($0.at("metadata", "name")?.string ?? ""): \($0.at("status", "nodeInfo", "kubeletVersion")?.string ?? "")" },
                            kind: "nodes"))
        let hot: [String] = nodes.compactMap { node in
            guard let name = node.at("metadata", "name")?.string else { return nil }
            let running = pods.filter { $0.at("spec", "nodeName")?.string == name && !["Succeeded", "Failed"].contains($0.at("status", "phase")?.string ?? "") }
            func share(_ resource: String) -> Double {
                let requested = running.reduce(0.0) { sum, pod in
                    sum + (pod.at("spec", "containers")?.items ?? []).reduce(0.0) { $0 + ($1.at("resources", "requests", resource)?.string.flatMap(KubeUsage.quantity) ?? 0) }
                }
                let allocatable = node.at("status", "allocatable", resource)?.string.flatMap(KubeUsage.quantity) ?? 0
                return allocatable > 0 ? requested / allocatable : 0
            }
            let cpu = share("cpu"), memory = share("memory")
            guard cpu > 0.9 || memory > 0.9 else { return nil }
            return String(localized: "\(name): CPU \(Int((cpu * 100).rounded()))%, memory \(Int((memory * 100).rounded()))% requested")
        }
        checks.append(.init(id: "capacity", group: .nodes, title: "Schedulable capacity", status: hot.isEmpty ? .ok : .warning,
                            detail: hot.isEmpty ? String(localized: "All nodes have room for new pods.")
                                : String(localized: "Requests on some nodes are above 90% of what they can give; new pods may stay Pending."),
                            items: hot, kind: "nodes"))

        // Core services
        let metricsOK = (metrics?.at("status", "conditions")?.items ?? []).contains { $0["type"]?.string == "Available" && $0["status"]?.string == "True" }
        checks.append(.init(id: "metrics", group: .services, title: "Metrics API", status: metricsOK ? .ok : .warning,
                            detail: metricsOK ? String(localized: "metrics-server is available: usage columns, the Overview and kubectl top work.")
                                : String(localized: "metrics-server is missing or not ready: no CPU or memory usage, and HPAs can't scale.")))
        let dns = deployments.first { $0.at("metadata", "name")?.string == "coredns" || $0.at("metadata", "labels", "k8s-app")?.string == "kube-dns" }
        let dnsReady = dns?.at("status", "readyReplicas")?.int ?? 0
        checks.append(.init(id: "dns", group: .services, title: "Cluster DNS", status: dns == nil ? .warning : dnsReady > 0 ? .ok : .failure,
                            detail: dns.map { String(localized: "\($0.at("metadata", "name")?.string ?? ""): \(dnsReady)/\($0.at("spec", "replicas")?.int ?? 0) ready.") }
                                ?? String(localized: "No CoreDNS or kube-dns Deployment in kube-system."),
                            kind: dns == nil ? nil : "deployments"))
        let isDefault = { (object: JSONNode, key: String) in
            object.at("metadata", "annotations", key)?.string == "true"
        }
        let defaultClass = storageClasses.first { isDefault($0, "storageclass.kubernetes.io/is-default-class") || isDefault($0, "storageclass.beta.kubernetes.io/is-default-class") }
        let classNames = storageClasses.compactMap { $0.at("metadata", "name")?.string }
        checks.append(.init(id: "storage", group: .services, title: "Default StorageClass", status: defaultClass == nil ? .warning : .ok,
                            detail: defaultClass.map { String(localized: "“\($0.at("metadata", "name")?.string ?? "")” (\($0["provisioner"]?.string ?? "")) is the default.") }
                                ?? (classNames.isEmpty ? String(localized: "There is no StorageClass: volume claims can't be provisioned.")
                                    : String(localized: "There are StorageClasses (\(classNames.joined(separator: ", "))) but none is the default: claims without a class stay Pending."))))
        let ingressNames = ingressClasses.map { ingress in
            "\(ingress.at("metadata", "name")?.string ?? "") (\(ingress.at("spec", "controller")?.string ?? ""))"
                + (isDefault(ingress, "ingressclass.kubernetes.io/is-default-class") ? String(localized: ", default") : "")
        }
        checks.append(.init(id: "ingress", group: .services, title: "Ingress controller", status: ingressNames.isEmpty ? .warning : .ok,
                            detail: ingressNames.isEmpty ? String(localized: "No ingress controller: Ingress objects have no effect.")
                                : String(localized: "IngressClasses: \(ingressNames.joined(separator: "; ")).")))

        // Workloads
        let failing = pods.filter { KubeKind.podStatus($0).1 == .failure }
        let pending = pods.filter { pod in
            guard pod.at("status", "phase")?.string == "Pending", let stamp = pod.at("metadata", "creationTimestamp")?.string,
                  let created = try? Date(stamp, strategy: .iso8601) else { return false }
            return now.timeIntervalSince(created) > 300
        }
        func place(_ pod: JSONNode) -> String { "\(pod.at("metadata", "namespace")?.string ?? "")/\(pod.at("metadata", "name")?.string ?? "")" }
        checks.append(.init(id: "pods", group: .workloads, title: "Failing pods", status: !failing.isEmpty ? .failure : !pending.isEmpty ? .warning : .ok,
                            detail: failing.isEmpty && pending.isEmpty ? String(localized: "No failing or stuck pods.")
                                : String(localized: "\(failing.count) failing, \(pending.count) pending for more than 5 minutes."),
                            items: Array((failing.map { "\(place($0)): \(KubeKind.podStatus($0).0)" }
                                         + pending.map { "\(place($0)): Pending for \(KubeKind.age($0.at("metadata", "creationTimestamp")?.string, now: now))" }).prefix(30)),
                            kind: "pods"))
        let system: Set<String> = ["kube-system", "kube-public", "kube-node-lease", "local-path-storage"]
        let unbounded = pods.filter { !system.contains($0.at("metadata", "namespace")?.string ?? "") && $0.at("status", "phase")?.string == "Running" }
            .flatMap { pod in
                (pod.at("spec", "containers")?.items ?? []).filter { $0.at("resources", "requests", "cpu") == nil && $0.at("resources", "requests", "memory") == nil }
                    .map { "\(place(pod)) · \($0["name"]?.string ?? "")" }
            }
        checks.append(.init(id: "requests", group: .workloads, title: "Resource requests", status: unbounded.isEmpty ? .ok : .warning,
                            detail: unbounded.isEmpty ? String(localized: "Every container outside kube-system declares resource requests.")
                                : String(localized: "\(unbounded.count) containers outside kube-system have no CPU or memory requests: the scheduler can't place them well and they're evicted first."),
                            items: Array(unbounded.prefix(30)), kind: "pods"))
        let blocking = budgets.filter { ($0.at("status", "expectedPods")?.int ?? 0) > 0 && ($0.at("status", "disruptionsAllowed")?.int ?? 0) == 0 }
        checks.append(.init(id: "pdb", group: .workloads, title: "Disruption budgets", status: blocking.isEmpty ? .ok : .warning,
                            detail: blocking.isEmpty ? String(localized: "No PodDisruptionBudget blocks draining a node.")
                                : String(localized: "These PodDisruptionBudgets allow no disruption now: draining nodes and upgrades wait on them."),
                            items: blocking.map(place)))
        let recent = warnings.filter { (try? Date(KubeKind.eventTime($0), strategy: .iso8601)).map { now.timeIntervalSince($0) < 3600 } ?? false }
        var reasons: [String: Int] = [:]
        for event in recent { reasons[event["reason"]?.string ?? "?", default: 0] += event["count"]?.int ?? 1 }
        checks.append(.init(id: "events", group: .workloads, title: "Warning events (last hour)", status: recent.count > 20 ? .warning : .info,
                            detail: recent.isEmpty ? String(localized: "No warning events in the last hour.") : String(localized: "\(recent.count) warning events in the last hour."),
                            items: reasons.sorted { $0.value > $1.value }.prefix(10).map { "\($0.key): \($0.value)" }, kind: "events"))

        // API usage
        if let clusterMinor, let releases {
            let found = releases.flatMap { KubeRemovedAPIs.found(in: $0.manifest, source: String(localized: "Helm release \($0.namespace)/\($0.name)"), clusterMinor: clusterMinor) }
            checks.append(.init(id: "deprecated", group: .apis, title: "Removed and deprecated APIs",
                                status: found.contains { $0.entry.removedIn <= clusterMinor } ? .failure : found.isEmpty ? .ok : .warning,
                                detail: found.isEmpty ? String(localized: "No Helm release uses an API version removed up to 1.\(clusterMinor + 2).")
                                    : String(localized: "Helm releases use API versions removed in this or one of the next two Kubernetes versions; upgrading them will fail."),
                                items: found.map { "\($0.source): \($0.entry.kind) \($0.entry.apiVersion) → \($0.entry.replacement) (removed in 1.\($0.entry.removedIn))" }))
        }
        return checks
    }
}
