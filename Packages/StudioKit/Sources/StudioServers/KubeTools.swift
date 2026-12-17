import Databases
import Foundation
import Kube
import MCP

/// AI Studio's own Kubernetes MCP server's tools, all of them reading: the clusters of the user's kubeconfig, read
/// from their API servers as the Kubernetes page reads them, signed in the kubeconfig's own way (tokens, token files,
/// client certificates, credential plugins). What an agent asks first has a tool of its own — is the cluster well
/// now (kube_status), what went wrong in a period (kube_errors), what is overloaded (kube_top) — and the rest is
/// logs and events for a period, and objects (the user, 2026-12-17: errors, slow things and status, each for a
/// period). Secrets show their keys, never their values.
public struct KubeTools: Sendable {
    /// What the server may see, from its environment.
    public struct Settings: Sendable, Equatable {
        /// KUBECONFIG: kubeconfig paths, colon-separated; KUBECONFIG of AI Studio's own environment, else
        /// ~/.kube/config, when nil.
        public var kubeconfig: String?
        /// KUBE_CONTEXT: the context a call that names none is about; the kubeconfig's current one when nil.
        public var defaultContext: String?
        /// KUBE_CONTEXTS_ALLOWED: when not empty, the only contexts answered.
        public var allowedContexts: [String]
        /// KUBE_NAMESPACES_FILTER: when not empty, the only namespaces answered.
        public var namespaces: [String]

        public init(kubeconfig: String? = nil, defaultContext: String? = nil, allowedContexts: [String] = [], namespaces: [String] = []) {
            self.kubeconfig = kubeconfig
            self.defaultContext = defaultContext
            self.allowedContexts = allowedContexts
            self.namespaces = namespaces
        }

        public static func from(environment: [String: String]) -> Settings {
            func given(_ name: String) -> String? {
                let value = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return value.isEmpty ? nil : value
            }
            func list(_ name: String) -> [String] {
                (environment[name] ?? "").split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).map(String.init)
            }
            return Settings(kubeconfig: given("KUBECONFIG"), defaultContext: given("KUBE_CONTEXT"),
                            allowedContexts: list("KUBE_CONTEXTS_ALLOWED"), namespaces: list("KUBE_NAMESPACES_FILTER"))
        }

        func allows(context name: String) -> Bool { allowedContexts.isEmpty || allowedContexts.contains(name) }
        func allows(namespace name: String) -> Bool { namespaces.isEmpty || namespaces.contains(name) }
    }

    /// One cluster's API server as the tools read it: a path's JSON, and text for logs.
    public struct API: Sendable {
        let json: @Sendable (_ path: String, _ query: [String: String]) async throws -> JSONNode
        let text: @Sendable (_ path: String, _ query: [String: String]) async throws -> String

        public init(json: @escaping @Sendable (String, [String: String]) async throws -> JSONNode,
                    text: @escaping @Sendable (String, [String: String]) async throws -> String) {
            self.json = json
            self.text = text
        }

        static func client(_ client: KubeClient) -> API {
            API(json: { try await client.get($0, query: $1) }, text: { try await client.text($0, query: $1) })
        }
    }

    /// The kubeconfig's contexts, read once, and one client for each context asked about.
    actor Clusters {
        typealias Load = @Sendable () async throws -> (contexts: [KubeContext], current: String?)
        typealias Connect = @Sendable (KubeContext) throws -> API

        private let load: Load
        private let connect: Connect
        private var read: (contexts: [KubeContext], current: String?)?
        private var apis: [String: API] = [:]

        init(load: @escaping Load, connect: @escaping Connect) {
            self.load = load
            self.connect = connect
        }

        func contexts() async throws -> (contexts: [KubeContext], current: String?) {
            if let read { return read }
            let loaded = try await load()
            read = loaded
            return loaded
        }

        /// The kubeconfig read again: the Kubernetes page may have added a cluster since.
        func reload() async throws -> (contexts: [KubeContext], current: String?) {
            read = nil
            apis = [:]
            return try await contexts()
        }

        func api(_ context: KubeContext) throws -> API {
            if let api = apis[context.name] { return api }
            let api = try connect(context)
            apis[context.name] = api
            return api
        }
    }

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    let settings: Settings
    let clusters: Clusters
    let now: @Sendable () -> Date

    public init(settings: Settings) {
        self.settings = settings
        clusters = Clusters(load: { try await KubeConfig.load(path: settings.kubeconfig) }, connect: { API.client(try KubeClient($0)) })
        now = { .now }
    }

    /// With the kubeconfig's contexts given and each context's API server answered by `connect`: for tests.
    init(settings: Settings, contexts: [KubeContext], current: String?, now: Date? = nil, connect: @escaping Clusters.Connect) {
        self.settings = settings
        clusters = Clusters(load: { (contexts, current) }, connect: connect)
        self.now = { now ?? .now }
    }

    // MARK: - Tools

    static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    static func integer(_ description: String) -> Value { .object(["type": "integer", "description": .string(description)]) }
    static func boolean(_ description: String) -> Value { .object(["type": "boolean", "description": .string(description)]) }

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let context = Self.string("The kubeconfig context, as kube_contexts lists it; the server's default when left out.")
        let namespace = Self.string(settings.namespaces.isEmpty ? "Only this namespace; every namespace when left out."
                                    : "Only this namespace, one of \(settings.namespaces.joined(separator: ", ")); all of them when left out.")
        let kind = Self.string("The kind: pods, deployments, statefulsets, daemonsets, replicasets, jobs, cronjobs, services, ingresses, configmaps, secrets, persistentvolumeclaims, persistentvolumes, nodes, namespaces, events, serviceaccounts, hpa, networkpolicies, storageclasses, roles…, or a custom resource by its plural, singular, kind or short name. kubectl's short names work (po, deploy, sts, svc, cm, pvc, no, ns).")
        func period(_ fallback: String) -> [String: Value] { ToolPeriod.schema(default: fallback) }
        return [
            Tool(name: "kube_contexts", description: "The kubeconfig's contexts this server may read, with their cluster and API server, the default one, and the namespaces it is limited to.",
                 inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "kube_compare_deployments", description: "Compare desired Deployment specs, labels and annotations across two allowed contexts in one namespace. Reports changed paths, images and replicas. Other values are withheld. Arrays are compared by position.",
                 inputSchema: KafkaTools.schema(["context": context, "other_context": Self.string("Second context"), "namespace": namespace,
                                                 "name": Self.string("Optional exact Deployment name for a focused comparison")],
                                                required: ["context", "other_context", "namespace"]), annotations: read),
            Tool(name: "kube_status", description: "The cluster's health now, only what needs attention: nodes (ready, memory/disk/PID pressure, kubelet version), pods not running or not ready by namespace with why, deployments, statefulsets and daemonsets short of ready replicas, containers restarted in the last hour, volume claims not bound, failed jobs and cronjobs whose last run failed. Start here; kube_errors tells what went wrong over a period.",
                 inputSchema: KafkaTools.schema(["context": context, "namespace": namespace]), annotations: read),
            Tool(name: "kube_errors", description: "What went wrong in a period: Warning events grouped by reason and object with their count, first and last time and message; containers crash-looping, failing to pull their image, failed or OOMKilled, with their last termination (reason, exit code, when) and the tail of the crashed container's log when it crashed in the period; jobs that failed in it; nodes that turned not ready. Kubernetes keeps events about an hour by default, so older periods show less of them.",
                 inputSchema: KafkaTools.schema(["context": context, "namespace": namespace].merging(period("the last hour")) { $1 }), annotations: read),
            Tool(name: "kube_logs", description: "Logs of a pod, or of a workload's pods (deployment/web, statefulset/db, daemonset/agent, job/migrate, cronjob/report — its last job), newest last, each line with its time. Narrow them by a period, a regular expression or to lines that look like errors. Several pods or containers are merged by time, each line marked with its pod and container.",
                 inputSchema: KafkaTools.schema([
                    "context": context,
                    "namespace": Self.string("The pod's namespace; found by the name when left out."),
                    "name": Self.string("A pod's name, or kind/name of a workload: deployment/web, statefulset/db, daemonset/x, replicaset/x, job/x, cronjob/x."),
                    "container": Self.string("Only this container; every container of the pod when left out."),
                    "previous": Self.boolean("The previous, crashed container's log instead of the running one's."),
                    "grep": Self.string("Only lines matching this regular expression, case-insensitive."),
                    "errors_only": Self.boolean("Only lines that look like errors: error, exception, fatal, panic, level=error, \"level\":\"error\", Go's E-lines, stack traces."),
                    "tail": Self.integer("At most this many of the newest lines; 200 by default, up to 2000."),
                 ].merging(period("none — the newest lines, however old")) { $1 }, required: ["name"]), annotations: read),
            Tool(name: "kube_events", description: "Events in a period, newest first: when, type, reason, the object, how many times and the message. Filter by namespace, object kind and name, type and reason.",
                 inputSchema: KafkaTools.schema([
                    "context": context, "namespace": namespace,
                    "kind": Self.string("Only events about objects of this kind, as Kubernetes names it: Pod, Deployment, Node, Job…"),
                    "name": Self.string("Only events about the object of this name."),
                    "type": .object(["type": "string", "enum": ["Normal", "Warning"], "description": "Only Normal or only Warning events."]),
                    "reason": Self.string("Only this reason, such as BackOff, FailedScheduling, Unhealthy, OOMKilling."),
                    "limit": Self.integer("Up to 300; 100 by default."),
                 ].merging(period("the last hour")) { $1 }), annotations: read),
            Tool(name: "kube_top", description: "What nodes and pods use now, from the metrics server (metrics.k8s.io): CPU and memory, of the node's allocatable or the pod's requests and limits, the busiest first; pods near their memory limit — the next OOMKill — and at their CPU limit flagged. Says so when the cluster has no metrics server.",
                 inputSchema: KafkaTools.schema([
                    "context": context, "namespace": namespace,
                    "what": .object(["type": "string", "enum": ["nodes", "pods", "both"], "description": "both by default; nodes leave the namespace out."]),
                    "sort": .object(["type": "string", "enum": ["cpu", "memory"], "description": "cpu by default."]),
                    "limit": Self.integer("Pods shown, up to 100; 20 by default. Pods near their limits are shown whatever the limit."),
                 ]), annotations: read),
            Tool(name: "kube_get", description: "Objects of a kind, a line each with what matters for it (status, ready, restarts, images, ports…), by namespace, label selector and field selector; or one object by name as YAML or JSON, without managedFields and kubectl's last-applied annotation. Secrets show their type and keys, never values.",
                 inputSchema: KafkaTools.schema([
                    "context": context, "namespace": namespace, "kind": kind,
                    "name": Self.string("One object's name: then the whole object."),
                    "label_selector": Self.string("Such as app=web,tier!=cache or 'env in (prod,stage)'."),
                    "field_selector": Self.string("Such as status.phase=Pending or spec.nodeName=node-1."),
                    "format": .object(["type": "string", "enum": ["yaml", "json"], "description": "For one object; yaml by default."]),
                    "limit": Self.integer("Objects listed, up to 500; 50 by default."),
                 ], required: ["kind"]), annotations: read),
            Tool(name: "kube_describe", description: "One object as kubectl describe tells it, compact: its state and conditions, containers with their last termination, requests and limits, a workload's pods, a node's pressure and capacity, a service's endpoints, a cronjob's last jobs — and its events.",
                 inputSchema: KafkaTools.schema([
                    "context": context,
                    "namespace": Self.string("The object's namespace; found by the name when left out."),
                    "kind": kind,
                    "name": Self.string("The object's name."),
                 ], required: ["kind", "name"]), annotations: read),
        ]
    }

    public var instructions: String {
        var text = "Kubernetes through AI Studio, read-only: the clusters of the kubeconfig"
        if !settings.allowedContexts.isEmpty { text += " (contexts \(settings.allowedContexts.joined(separator: ", ")))" }
        if !settings.namespaces.isEmpty { text += ", namespaces \(settings.namespaces.joined(separator: ", "))" }
        text += ". Start with kube_status for the cluster's health now and kube_errors for what went wrong in a period (the last hour by default); "
            + "then kube_logs, kube_events and kube_describe to dig in, kube_top for what is overloaded or near its limits, kube_get for objects. "
            + "Periods are since and until: 15m, 2h, 1d, today, or ISO times. Secrets show their keys, never values."
        return text
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            return CallTool.Result(content: [.text(text: try ToolOutput.text(answer), annotations: nil, _meta: nil)])
        } catch let failure as KubeClient.Failure where failure.isForbidden {
            return CallTool.Result(content: [.text(text: "The cluster refused: \(failure.message)", annotations: nil, _meta: nil)], isError: true)
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        switch name {
        case "kube_contexts": return try await contexts()
        case "kube_compare_deployments": return try await compareDeployments(arguments)
        case "kube_status": return try await status(arguments)
        case "kube_errors": return try await errors(arguments)
        case "kube_logs": return try await logs(arguments)
        case "kube_events": return try await events(arguments)
        case "kube_top": return try await top(arguments)
        case "kube_get": return try await get(arguments)
        case "kube_describe": return try await describe(arguments)
        default: throw Problem("No tool \(name).")
        }
    }

    // MARK: - Contexts and namespaces

    static func text(_ arguments: [String: Value], _ name: String) -> String {
        arguments[name]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The context a call is about, and its API server; one not allowed is refused, and named in the refusal with
    /// those that are.
    func target(_ arguments: [String: Value]) async throws -> (context: KubeContext, api: API) {
        do {
            return try await target(arguments, in: try await clusters.contexts())
        } catch let missing as Missing {
            // Not in the kubeconfig as first read: read once more.
            do { return try await target(arguments, in: try await clusters.reload()) } catch is Missing { throw Problem(missing.message) }
        }
    }

    /// A context the kubeconfig doesn't have.
    private struct Missing: Error { let message: String }

    private func target(_ arguments: [String: Value], in read: (contexts: [KubeContext], current: String?)) async throws -> (context: KubeContext, api: API) {
        let (contexts, current) = read
        let allowed = contexts.filter { settings.allows(context: $0.name) }.map(\.name)
        let asked = Self.text(arguments, "context")
        let name: String
        if !asked.isEmpty {
            name = asked
        } else if let preset = settings.defaultContext {
            name = preset
        } else if let current, settings.allows(context: current) {
            name = current
        } else if let first = allowed.first {
            name = first
        } else {
            throw Problem(contexts.isEmpty ? "The kubeconfig has no contexts." : "None of the kubeconfig's contexts is allowed for this server.")
        }
        guard settings.allows(context: name) else {
            throw Problem("The context \(name) isn't allowed for this server. Allowed: \(settings.allowedContexts.joined(separator: ", ")).")
        }
        guard let context = contexts.first(where: { $0.name == name }) else {
            throw Missing(message: "No context \(name) in the kubeconfig. It has: \(allowed.joined(separator: ", ")).")
        }
        return (context, try await clusters.api(context))
    }

    /// Where a list is read: the namespace asked, refused outside the filter; else each namespace of the filter,
    /// or the whole cluster (nil) without one.
    func scopes(_ arguments: [String: Value]) throws -> [String?] {
        let asked = Self.text(arguments, "namespace")
        if !asked.isEmpty {
            guard settings.allows(namespace: asked) else { throw refusal(asked) }
            return [asked]
        }
        return settings.namespaces.isEmpty ? [nil] : settings.namespaces
    }

    func refusal(_ namespace: String) -> Problem {
        Problem("The namespace \(namespace) isn't allowed for this server. Allowed: \(settings.namespaces.joined(separator: ", ")).")
    }

    func contexts() async throws -> Any {
        let (contexts, current) = try await clusters.contexts()
        let preset = settings.defaultContext ?? (current.flatMap { settings.allows(context: $0) ? $0 : nil }) ?? contexts.first { settings.allows(context: $0.name) }?.name
        var answer: [String: Any] = [
            "contexts": contexts.filter { settings.allows(context: $0.name) }.map { context in
                Self.fields(["name": context.name, "cluster": context.cluster, "server": context.server.absoluteString, "namespace": context.namespace,
                             "default": context.name == preset ? true : nil])
            },
        ]
        let hidden = contexts.filter { !settings.allows(context: $0.name) }.count
        if hidden > 0 { answer["not_allowed"] = "\(hidden) more contexts in the kubeconfig aren't allowed for this server." }
        if !settings.namespaces.isEmpty { answer["namespaces"] = settings.namespaces }
        return answer
    }

    // MARK: - Kinds

    /// A kind of object and where the API keeps it.
    struct Resource: Sendable, Hashable {
        let kind: String
        let plural: String
        let base: String
        let namespaced: Bool
        var aliases: [String] = []
        var columns: [KubePrinterColumn] = []

        func path(namespace: String?) -> String {
            if namespaced, let namespace, !namespace.isEmpty { return "\(base)/namespaces/\(namespace)/\(plural)" }
            return "\(base)/\(plural)"
        }

        func path(of name: String, namespace: String?) -> String { path(namespace: namespace) + "/" + name }

        func matches(_ word: String) -> Bool {
            word == plural || word == kind.lowercased() || aliases.contains(word)
        }

        static let pod = Resource(kind: "Pod", plural: "pods", base: "/api/v1", namespaced: true, aliases: ["po"])
        static let node = Resource(kind: "Node", plural: "nodes", base: "/api/v1", namespaced: false, aliases: ["no"])
        static let event = Resource(kind: "Event", plural: "events", base: "/api/v1", namespaced: true, aliases: ["ev"])
        static let deployment = Resource(kind: "Deployment", plural: "deployments", base: "/apis/apps/v1", namespaced: true, aliases: ["deploy"])
        static let statefulSet = Resource(kind: "StatefulSet", plural: "statefulsets", base: "/apis/apps/v1", namespaced: true, aliases: ["sts"])
        static let daemonSet = Resource(kind: "DaemonSet", plural: "daemonsets", base: "/apis/apps/v1", namespaced: true, aliases: ["ds"])
        static let replicaSet = Resource(kind: "ReplicaSet", plural: "replicasets", base: "/apis/apps/v1", namespaced: true, aliases: ["rs"])
        static let job = Resource(kind: "Job", plural: "jobs", base: "/apis/batch/v1", namespaced: true)
        static let cronJob = Resource(kind: "CronJob", plural: "cronjobs", base: "/apis/batch/v1", namespaced: true, aliases: ["cj"])
        static let claim = Resource(kind: "PersistentVolumeClaim", plural: "persistentvolumeclaims", base: "/api/v1", namespaced: true, aliases: ["pvc"])
        static let service = Resource(kind: "Service", plural: "services", base: "/api/v1", namespaced: true, aliases: ["svc"])
        static let secret = Resource(kind: "Secret", plural: "secrets", base: "/api/v1", namespaced: true)
        static let namespace = Resource(kind: "Namespace", plural: "namespaces", base: "/api/v1", namespaced: false, aliases: ["ns"])

        static let builtIn: [Resource] = [
            pod, node, event, deployment, statefulSet, daemonSet, replicaSet, job, cronJob, claim, service, secret, namespace,
            Resource(kind: "ConfigMap", plural: "configmaps", base: "/api/v1", namespaced: true, aliases: ["cm"]),
            Resource(kind: "PersistentVolume", plural: "persistentvolumes", base: "/api/v1", namespaced: false, aliases: ["pv"]),
            Resource(kind: "ServiceAccount", plural: "serviceaccounts", base: "/api/v1", namespaced: true, aliases: ["sa"]),
            Resource(kind: "Endpoints", plural: "endpoints", base: "/api/v1", namespaced: true, aliases: ["ep"]),
            Resource(kind: "ResourceQuota", plural: "resourcequotas", base: "/api/v1", namespaced: true, aliases: ["quota"]),
            Resource(kind: "LimitRange", plural: "limitranges", base: "/api/v1", namespaced: true, aliases: ["limits"]),
            Resource(kind: "Ingress", plural: "ingresses", base: "/apis/networking.k8s.io/v1", namespaced: true, aliases: ["ing"]),
            Resource(kind: "IngressClass", plural: "ingressclasses", base: "/apis/networking.k8s.io/v1", namespaced: false),
            Resource(kind: "NetworkPolicy", plural: "networkpolicies", base: "/apis/networking.k8s.io/v1", namespaced: true, aliases: ["netpol"]),
            Resource(kind: "HorizontalPodAutoscaler", plural: "horizontalpodautoscalers", base: "/apis/autoscaling/v2", namespaced: true, aliases: ["hpa"]),
            Resource(kind: "PodDisruptionBudget", plural: "poddisruptionbudgets", base: "/apis/policy/v1", namespaced: true, aliases: ["pdb"]),
            Resource(kind: "StorageClass", plural: "storageclasses", base: "/apis/storage.k8s.io/v1", namespaced: false, aliases: ["sc"]),
            Resource(kind: "Role", plural: "roles", base: "/apis/rbac.authorization.k8s.io/v1", namespaced: true),
            Resource(kind: "RoleBinding", plural: "rolebindings", base: "/apis/rbac.authorization.k8s.io/v1", namespaced: true),
            Resource(kind: "ClusterRole", plural: "clusterroles", base: "/apis/rbac.authorization.k8s.io/v1", namespaced: false),
            Resource(kind: "ClusterRoleBinding", plural: "clusterrolebindings", base: "/apis/rbac.authorization.k8s.io/v1", namespaced: false),
            Resource(kind: "CustomResourceDefinition", plural: "customresourcedefinitions", base: "/apis/apiextensions.k8s.io/v1", namespaced: false, aliases: ["crd", "crds"]),
        ]
    }

    /// The kind a word names: a built-in one, else a custom resource the cluster defines.
    func resource(_ word: String, api: API) async throws -> Resource {
        let lower = word.trimmingCharacters(in: .whitespaces).lowercased()
        guard !lower.isEmpty else { throw Problem("Give the kind, such as pods or deployments.") }
        // "deployments.apps" as kubectl takes it.
        let bare = lower.split(separator: ".").first.map(String.init) ?? lower
        if let found = Resource.builtIn.first(where: { $0.matches(lower) }) ?? Resource.builtIn.first(where: { $0.matches(bare) }) { return found }
        let definitions = (try? await api.json("/apis/apiextensions.k8s.io/v1/customresourcedefinitions", [:]))?["items"]?.items ?? []
        for definition in definitions {
            let names = definition.at("spec", "names")
            let group = definition.at("spec", "group")?.string ?? ""
            let words = [names?["plural"]?.string, names?["singular"]?.string, names?["kind"]?.string?.lowercased()].compactMap { $0 }
                + (names?["shortNames"]?.items.compactMap(\.string) ?? [])
            guard words.contains(lower) || words.contains(bare) && lower.hasSuffix("." + group) || words.map({ "\($0).\(group)" }).contains(lower),
                  let custom = KubeKind.custom(definition) else { continue }
            return Resource(kind: names?["kind"]?.string ?? custom.title, plural: custom.plural, base: custom.base, namespaced: custom.namespaced,
                            columns: custom.printerColumns.filter { $0.priority == 0 })
        }
        throw Problem("No kind \(word) in this cluster. Built in: \(Resource.builtIn.map(\.plural).joined(separator: ", ")); custom resources by their plural, as kube_get kind=crd lists them.")
    }

    // MARK: - Reading

    /// Every object of a resource in each scope, in pages of 500, up to `cap`; whether more were left.
    func list(_ api: API, _ resource: Resource, _ scopes: [String?], query: [String: String] = [:], cap: Int = 10_000) async throws -> (items: [JSONNode], more: Bool) {
        var items: [JSONNode] = []
        for scope in resource.namespaced ? scopes : [nil] {
            var token = ""
            repeat {
                var query = query
                query["limit"] = String(min(500, cap - items.count))
                if !token.isEmpty { query["continue"] = token }
                let page = try await api.json(resource.path(namespace: scope), query)
                items += page["items"]?.items ?? []
                token = page.at("metadata", "continue")?.string ?? ""
            } while !token.isEmpty && items.count < cap
            if items.count >= cap { return (items, !token.isEmpty || scope != scopes.last) }
        }
        // A cluster-scoped kind with a namespace filter: only the namespaces allowed.
        if resource.plural == "namespaces", !settings.namespaces.isEmpty {
            items = items.filter { settings.allows(namespace: $0.at("metadata", "name")?.string ?? "") }
        }
        return (items, false)
    }

    func all(_ api: API, _ resource: Resource, _ scopes: [String?], query: [String: String] = [:]) async throws -> [JSONNode] {
        try await list(api, resource, scopes, query: query).items
    }

    /// One object by name: in the namespace asked, else found by its name in every namespace allowed — one found is
    /// it, several are named back to choose from.
    func object(_ api: API, _ resource: Resource, name: String, arguments: [String: Value]) async throws -> JSONNode {
        guard !name.isEmpty else { throw Problem("Give the \(resource.kind)'s name.") }
        guard resource.namespaced else { return try await api.json(resource.path(of: name, namespace: nil), [:]) }
        let asked = Self.text(arguments, "namespace")
        if !asked.isEmpty {
            guard settings.allows(namespace: asked) else { throw refusal(asked) }
            return try await api.json(resource.path(of: name, namespace: asked), [:])
        }
        let found = try await list(api, resource, settings.namespaces.isEmpty ? [nil] : settings.namespaces,
                                   query: ["fieldSelector": "metadata.name=\(name)"], cap: 50).items
        guard let first = found.first else { throw Problem("No \(resource.kind) \(name) in \(settings.namespaces.isEmpty ? "any namespace" : settings.namespaces.joined(separator: ", ")).") }
        guard found.count == 1 else {
            throw Problem("\(resource.kind) \(name) is in several namespaces: \(found.compactMap { $0.at("metadata", "namespace")?.string }.joined(separator: ", ")). Give the namespace.")
        }
        return first
    }

    // MARK: - Answers' pieces

    /// A JSON object without the values that say nothing: nil, empty text, empty lists and objects.
    static func fields(_ pairs: [String: Any?]) -> [String: Any] {
        var object: [String: Any] = [:]
        for (key, value) in pairs {
            guard let value else { continue }
            if let text = value as? String, text.isEmpty { continue }
            if let list = value as? [Any], list.isEmpty { continue }
            if let map = value as? [String: Any], map.isEmpty { continue }
            object[key] = value
        }
        return object
    }

    /// A Kubernetes time, with or without fractions of a second.
    static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if let date = try? Date(text, strategy: .iso8601) { return date }
        let whole = text.replacing(/\.\d+/, with: "")
        return try? Date(whole, strategy: .iso8601)
    }

    static func iso(_ text: String?) -> String? { date(text).map(ToolPeriod.iso) }

    static func line(_ text: String?, _ limit: Int = 300) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    static func name(_ object: JSONNode) -> String { object.at("metadata", "name")?.string ?? "" }
    static func namespace(_ object: JSONNode) -> String { object.at("metadata", "namespace")?.string ?? "" }

    /// `namespace/name`, or the name of a cluster-wide object.
    static func reference(_ object: JSONNode) -> String {
        let namespace = namespace(object)
        return namespace.isEmpty ? name(object) : "\(namespace)/\(name(object))"
    }

    static func owner(_ object: JSONNode) -> (kind: String, name: String)? {
        let owners = object.at("metadata", "ownerReferences")?.items ?? []
        guard let owner = owners.first(where: { $0["controller"] == .bool(true) }) ?? owners.first,
              let kind = owner["kind"]?.string, let name = owner["name"]?.string else { return nil }
        return (kind, name)
    }

    /// An event's last time, as the API keeps it in its several versions.
    static func eventLast(_ event: JSONNode) -> Date? {
        date(event["lastTimestamp"]?.string) ?? date(event.at("series", "lastObservedTime")?.string) ?? date(event["eventTime"]?.string)
            ?? date(event["firstTimestamp"]?.string) ?? date(event.at("metadata", "creationTimestamp")?.string)
    }

    static func eventFirst(_ event: JSONNode) -> Date? {
        date(event["firstTimestamp"]?.string) ?? date(event["eventTime"]?.string) ?? date(event.at("metadata", "creationTimestamp")?.string) ?? eventLast(event)
    }

    static func eventCount(_ event: JSONNode) -> Int { event["count"]?.int ?? event.at("series", "count")?.int ?? 1 }

    static func involved(_ event: JSONNode) -> (kind: String, name: String, namespace: String) {
        let object = event["involvedObject"] ?? event["regarding"]
        return (object?["kind"]?.string ?? "", object?["name"]?.string ?? "", object?["namespace"]?.string ?? namespace(event))
    }
}

extension KubeTools {
    func compareDeployments(_ arguments: [String: Value]) async throws -> Any {
        let second = Self.text(arguments, "other_context")
        guard !second.isEmpty, !Self.text(arguments, "context").isEmpty, !Self.text(arguments, "namespace").isEmpty else {
            throw Problem("Give context, other_context and namespace.")
        }
        let namespace = Self.text(arguments, "namespace")
        let requested = Self.text(arguments, "name")
        func validLabel(_ label: Substring) -> Bool {
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
        guard validLabel(namespace[...]), requested.isEmpty || (requested.count <= 253 &&
              requested.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(validLabel)) else {
            throw Problem("Invalid namespace or Deployment name.")
        }
        let query = requested.isEmpty ? [:] : ["fieldSelector": "metadata.name=" + requested]
        let scopes = try scopes(arguments)
        let first = try await target(arguments)
        var other = arguments
        other["context"] = .string(second)
        let last = try await target(other)
        func snapshot(_ api: API) async throws -> [String: JSONNode] {
            let response = try await list(api, .deployment, scopes, query: query)
            guard !response.more else { throw Problem("Too many deployments for a complete comparison.") }
            var result: [String: JSONNode] = [:]
            for item in response.items {
                let name = Self.name(item)
                if !requested.isEmpty && name != requested { continue }
                guard !name.isEmpty, result[name] == nil, case .object = item["spec"] else {
                    throw Problem("Incomplete or ambiguous Deployment list.")
                }
                result[name] = item
            }
            return result
        }
        let a = try await snapshot(first.api)
        let b = try await snapshot(last.api)
        let names = Set(a.keys).union(b.keys).sorted()
        if !requested.isEmpty && names.isEmpty { throw Problem("Deployment missing in both contexts.") }
        let changes: [[String: Any]] = names.compactMap { name in
            let before = a[name], after = b[name]
            let paths = Self.deploymentPaths(before, after)
            guard !paths.isEmpty else { return nil }
            return ["deployment": name, "change": before == nil ? "added" : after == nil ? "removed" : "modified",
                    "before": Self.deploymentSummary(before), "after": Self.deploymentSummary(after),
                    "changed_paths": Array(paths.prefix(100)), "omitted_paths": max(0, paths.count - 100)]
        }
        return ["from": first.context.name, "to": last.context.name, "namespace": namespace,
                "compared": names.count, "changed": changes.count, "differences": changes] as [String: Any]
    }

    private static func deploymentSummary(_ item: JSONNode?) -> [String: String] {
        guard let item else { return [:] }
        var values = ["replicas": String(item.at("spec", "replicas")?.int ?? 1)]
        for field in ["containers", "initContainers"] {
            for container in item.at("spec", "template", "spec", field)?.items ?? [] {
                guard let name = container["name"]?.string else { continue }
                values[field + "/" + name] = container["image"]?.string
            }
        }
        return values
    }

    /// Compare desired state only. Never copy free-form map keys or leaf values into the path report.
    static func deploymentPaths(_ before: JSONNode?, _ after: JSONNode?) -> [String] {
        guard let before, let after else { return ["$"] }
        var paths: [String] = []
        let opaque: Set<String> = ["labels", "annotations", "matchLabels", "nodeSelector", "data", "options"]
        func visit(_ a: JSONNode?, _ b: JSONNode?, _ path: String, hidden: Bool = false) {
            switch (a, b) {
            case (.object(let lhs), .object(let rhs)):
                let left = Dictionary(lhs.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
                let right = Dictionary(rhs.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
                for key in Set(left.keys).union(right.keys).sorted() {
                    if path == "metadata.annotations" && ["kubectl.kubernetes.io/last-applied-configuration",
                                                           "deployment.kubernetes.io/revision"].contains(key) { continue }
                    let child = hidden ? path : path + "." + key
                    visit(left[key], right[key], child, hidden: hidden || opaque.contains(key))
                }
            case (.array(let lhs), .array(let rhs)):
                for index in 0..<max(lhs.count, rhs.count) {
                    visit(index < lhs.count ? lhs[index] : nil, index < rhs.count ? rhs[index] : nil,
                          hidden ? path : path + "[\(index)]", hidden: hidden)
                }
            default:
                if a != b && paths.last != path { paths.append(path) }
            }
        }
        visit(before["spec"], after["spec"], "spec")
        for field in ["labels", "annotations"] {
            visit(before.at("metadata", field) ?? .object([]), after.at("metadata", field) ?? .object([]),
                  "metadata." + field, hidden: true)
        }
        return paths
    }
}
