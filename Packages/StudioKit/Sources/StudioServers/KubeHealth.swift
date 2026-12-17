import Databases
import Foundation
import Kube
import MCP

/// kube_status, kube_errors and kube_top: the cluster's health now, what went wrong in a period, and what is busy.
/// Each reads its lists at once and tells only what needs attention, so an agent that asks often reads little.
extension KubeTools {
    /// Reasons a container waits for that mean it won't start by itself.
    static let stuckReasons: Set = ["CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "InvalidImageName", "CreateContainerConfigError",
                                    "CreateContainerError", "RunContainerError", "ContainerCannotRun", "PreCreateHookError", "PostStartHookError"]

    // MARK: - kube_status

    func status(_ arguments: [String: Value]) async throws -> Any {
        let (context, api) = try await target(arguments)
        let scopes = try scopes(arguments)
        async let nodes = all(api, .node, [nil])
        async let pods = all(api, .pod, scopes)
        async let deployments = all(api, .deployment, scopes)
        async let statefulSets = all(api, .statefulSet, scopes)
        async let daemonSets = all(api, .daemonSet, scopes)
        async let claims = all(api, .claim, scopes)
        async let jobs = all(api, .job, scopes)
        async let version = try? api.json("/version", [:])
        var answer = Self.status(nodes: try await nodes, pods: try await pods,
                                 workloads: [("Deployment", try await deployments), ("StatefulSet", try await statefulSets), ("DaemonSet", try await daemonSets)],
                                 claims: try await claims, jobs: try await jobs, now: now())
        answer["context"] = context.name
        if let version = await version?["gitVersion"]?.string { answer["version"] = version }
        if !settings.namespaces.isEmpty || !Self.text(arguments, "namespace").isEmpty { answer["namespaces"] = scopes.compactMap { $0 } }
        return answer
    }

    static func status(nodes: [JSONNode], pods: [JSONNode], workloads: [(kind: String, items: [JSONNode])], claims: [JSONNode], jobs: [JSONNode],
                       now: Date) -> [String: Any] {
        var answer: [String: Any] = [:]

        // Nodes: all of them when few, else those not well.
        let nodeRows: [(ok: Bool, row: [String: Any])] = nodes.map { node in
            let conditions = node.at("status", "conditions")?.items ?? []
            let ready = KubeKind.nodeReady(node)
            let pressures = conditions.filter { $0["type"]?.string != "Ready" && $0["status"]?.string == "True" }.compactMap { $0["type"]?.string }
            let cordoned = node.at("spec", "unschedulable") == .bool(true)
            let status = ([ready ? "Ready" : "NotReady"] + pressures + (cordoned ? ["SchedulingDisabled"] : [])).joined(separator: ", ")
            let why = ready ? nil : line(conditions.first { $0["type"]?.string == "Ready" }?["message"]?.string)
            return (ready && pressures.isEmpty && !cordoned,
                    fields(["name": name(node), "status": status, "version": node.at("status", "nodeInfo", "kubeletVersion")?.string, "why": why]))
        }
        let readyNodes = nodes.filter(KubeKind.nodeReady).count
        answer["nodes"] = fields([
            "ready": "\(readyNodes)/\(nodes.count)",
            "versions": Array(Set(nodes.compactMap { $0.at("status", "nodeInfo", "kubeletVersion")?.string })).sorted(),
            "list": nodes.count <= 10 ? nodeRows.map(\.row) : nil,
            "not_ok": nodes.count > 10 ? nodeRows.filter { !$0.ok }.prefix(30).map(\.row) : nil,
        ])

        // Pods not running or not ready, by namespace.
        var troubled: [String: [[String: Any]]] = [:]
        var troubledCount = 0
        var running = 0
        for pod in pods {
            let (status, tone) = KubeKind.podStatus(pod)
            if status == "Running", tone == .ok { running += 1 }
            guard tone == .failure || tone == .warning else { continue }
            troubledCount += 1
            let namespace = namespace(pod)
            guard troubled[namespace, default: []].count < 20 else { continue }
            troubled[namespace, default: []].append(podRow(pod, status: status, now: now))
        }
        answer["pods"] = fields(["total": pods.count, "running": running, "not_ok": troubledCount])
        if !troubled.isEmpty { answer["pods_not_ok"] = troubled }
        if troubledCount > troubled.values.reduce(0, { $0 + $1.count }) {
            answer["pods_note"] = "At most 20 a namespace shown; give namespace for the rest."
        }

        // Workloads short of ready replicas, or whose rollout is stuck.
        var short: [[String: Any]] = []
        for (kind, items) in workloads {
            for item in items {
                let health = KubeKind.workloadHealth(item, kind: kind.lowercased() + "s")
                let conditions = item.at("status", "conditions")?.items ?? []
                let stuck = conditions.first { condition in
                    (condition["type"]?.string == "Progressing" && condition["status"]?.string == "False")
                        || (condition["type"]?.string == "ReplicaFailure" && condition["status"]?.string == "True")
                }
                guard health.ready < health.desired || stuck != nil else { continue }
                short.append(fields([
                    "kind": kind, "namespace": namespace(item), "name": name(item), "ready": "\(health.ready)/\(health.desired)",
                    "why": line(stuck?["message"]?.string ?? conditions.first { $0["type"]?.string == "Available" && $0["status"]?.string == "False" }?["message"]?.string),
                ]))
            }
        }
        if !short.isEmpty { answer["workloads_not_ready"] = Array(short.prefix(50)) }

        // Containers restarted in the last hour.
        let hourAgo = now.addingTimeInterval(-3600)
        var restarts: [(Date, [String: Any])] = []
        for pod in pods {
            for status in containerStatuses(pod) {
                guard let terminated = status.at("lastState", "terminated"), let finished = date(terminated["finishedAt"]?.string), finished >= hourAgo else { continue }
                restarts.append((finished, fields([
                    "namespace": namespace(pod), "pod": name(pod), "container": status["name"]?.string, "restarts": status["restartCount"]?.int,
                    "last": fields(["reason": terminated["reason"]?.string, "exit_code": terminated["exitCode"]?.int, "at": ToolPeriod.iso(finished)]),
                ])))
            }
        }
        if !restarts.isEmpty { answer["restarted_last_hour"] = restarts.sorted { $0.0 > $1.0 }.prefix(30).map(\.1) }

        // Volume claims not bound.
        let pending = claims.filter { $0.at("status", "phase")?.string != "Bound" }.map { claim in
            fields(["namespace": namespace(claim), "name": name(claim), "phase": claim.at("status", "phase")?.string ?? "Pending",
                    "storage_class": claim.at("spec", "storageClassName")?.string, "age": KubeKind.age(claim.at("metadata", "creationTimestamp")?.string, now: now)])
        }
        if !pending.isEmpty { answer["volume_claims_not_bound"] = Array(pending.prefix(30)) }

        // Failed jobs: a cronjob's only when its last run failed.
        let failed = lastRunsFailed(jobs).map { job in failedJob(job) }
        if !failed.isEmpty { answer["jobs_failed"] = Array(failed.prefix(30)) }

        answer["next"] = "kube_errors tells what went wrong over a period; kube_describe and kube_logs a pod's story."
        return answer
    }

    /// A pod as status and errors show it: its state, ready containers, restarts, node, age, and why it isn't well.
    static func podRow(_ pod: JSONNode, status: String, now: Date) -> [String: Any] {
        let statuses = pod.at("status", "containerStatuses")?.items ?? []
        let ready = statuses.filter { $0["ready"] == .bool(true) }.count
        let restarts = statuses.reduce(0) { $0 + ($1["restartCount"]?.int ?? 0) }
        let unscheduled = (pod.at("status", "conditions")?.items ?? []).first { $0["type"]?.string == "PodScheduled" && $0["status"]?.string == "False" }
        let waiting = containerStatuses(pod).compactMap { $0.at("state", "waiting") }.first { $0["message"] != nil }
        return fields([
            "pod": name(pod), "status": status, "ready": "\(ready)/\(pod.at("spec", "containers")?.items.count ?? statuses.count)",
            "restarts": restarts > 0 ? restarts : nil, "node": pod.at("spec", "nodeName")?.string,
            "age": KubeKind.age(pod.at("metadata", "creationTimestamp")?.string, now: now),
            "why": line(unscheduled?["message"]?.string ?? waiting?["message"]?.string ?? pod.at("status", "message")?.string, 200),
        ])
    }

    static func containerStatuses(_ pod: JSONNode) -> [JSONNode] {
        (pod.at("status", "initContainerStatuses")?.items ?? []) + (pod.at("status", "containerStatuses")?.items ?? [])
    }

    static func jobFailed(_ job: JSONNode) -> JSONNode? {
        (job.at("status", "conditions")?.items ?? []).first { $0["type"]?.string == "Failed" && $0["status"]?.string == "True" }
    }

    /// Jobs that failed, a cronjob's only when it is its newest.
    static func lastRunsFailed(_ jobs: [JSONNode]) -> [JSONNode] {
        var newest: [String: JSONNode] = [:]
        var standalone: [JSONNode] = []
        for job in jobs {
            guard let owner = owner(job), owner.kind == "CronJob" else {
                if jobFailed(job) != nil { standalone.append(job) }
                continue
            }
            let key = "\(namespace(job))/\(owner.name)"
            let created = job.at("metadata", "creationTimestamp")?.string ?? ""
            if (newest[key]?.at("metadata", "creationTimestamp")?.string ?? "") <= created { newest[key] = job }
        }
        return (standalone + newest.values.filter { jobFailed($0) != nil }).sorted { reference($0) < reference($1) }
    }

    static func failedJob(_ job: JSONNode) -> [String: Any] {
        let condition = jobFailed(job)
        return fields([
            "namespace": namespace(job), "job": name(job), "cronjob": owner(job).flatMap { $0.kind == "CronJob" ? $0.name : nil },
            "reason": condition?["reason"]?.string, "message": line(condition?["message"]?.string),
            "at": iso(condition?["lastTransitionTime"]?.string), "failed_pods": job.at("status", "failed")?.int,
        ])
    }

    // MARK: - kube_errors

    /// A container in trouble: stuck now, or ended badly; `crashed` when it ended in the period, so its log's tail
    /// tells why.
    struct Trouble: Sendable {
        let namespace: String
        let pod: String
        let container: String
        var state: String?
        var message: String?
        var restarts: Int
        var reason: String?
        var exitCode: Int?
        var finished: Date?
        /// Whether the log to read is the previous container's (it restarted) rather than the one there now.
        var previous: Bool
        var crashed: Bool
    }

    static func troubles(_ pods: [JSONNode], period: ToolPeriod) -> [Trouble] {
        var found: [Trouble] = []
        for pod in pods {
            let succeeded = pod.at("status", "phase")?.string == "Succeeded"
            var any = false
            for status in containerStatuses(pod) {
                let waiting = status.at("state", "waiting")
                let terminatedNow = status.at("state", "terminated")
                let last = status.at("lastState", "terminated")
                let waitingReason = waiting?["reason"]?.string
                let stuck = waitingReason.map { stuckReasons.contains($0) } ?? false
                let endedBadly = !succeeded && terminatedNow.map { ($0["exitCode"]?.int ?? 0) != 0 } ?? false
                let lastFinished = date(last?["finishedAt"]?.string)
                let crashedLast = last.map { ($0["exitCode"]?.int ?? 0) != 0 || $0["reason"]?.string == "OOMKilled" } ?? false
                let crashedInPeriod = crashedLast && lastFinished.map(period.contains) == true
                let endedInPeriod = endedBadly && date(terminatedNow?["finishedAt"]?.string).map(period.contains) == true
                guard stuck || endedBadly || crashedInPeriod else { continue }
                any = true
                let ended = endedBadly ? terminatedNow : last
                found.append(Trouble(
                    namespace: namespace(pod), pod: name(pod), container: status["name"]?.string ?? "",
                    state: waitingReason ?? terminatedNow?["reason"]?.string ?? (status.at("state", "running") != nil ? "Running" : nil),
                    message: line(waiting?["message"]?.string ?? terminatedNow?["message"]?.string, 200), restarts: status["restartCount"]?.int ?? 0,
                    reason: ended?["reason"]?.string, exitCode: ended?["exitCode"]?.int, finished: date(ended?["finishedAt"]?.string),
                    previous: !endedBadly, crashed: crashedInPeriod || endedInPeriod))
            }
            // A pod failed as a whole — evicted, its node lost — with nothing said of its containers.
            if !any, pod.at("status", "phase")?.string == "Failed", let reason = pod.at("status", "reason")?.string {
                found.append(Trouble(namespace: namespace(pod), pod: name(pod), container: "", state: reason, message: line(pod.at("status", "message")?.string, 200),
                                     restarts: 0, previous: false, crashed: false))
            }
        }
        return found.sorted { ($0.finished ?? .distantPast, $0.pod) > ($1.finished ?? .distantPast, $1.pod) }
    }

    /// Warning events that happened in the period, grouped by reason and object: how many, first, last, and the
    /// newest message.
    static func groupedWarnings(_ events: [JSONNode], period: ToolPeriod) -> [[String: Any]] {
        struct Group { var count = 0; var first = Date.distantFuture; var last = Date.distantPast; var message = ""; var kind = ""; var name = ""; var namespace = ""; var reason = "" }
        var groups: [String: Group] = [:]
        for event in events where event["type"]?.string == "Warning" {
            guard let last = eventLast(event) else { continue }
            let first = eventFirst(event) ?? last
            guard last >= period.start, first <= period.end else { continue }
            let object = involved(event)
            let reason = event["reason"]?.string ?? ""
            let key = [object.namespace, object.kind, object.name, reason].joined(separator: "\u{1}")
            var group = groups[key] ?? Group(kind: object.kind, name: object.name, namespace: object.namespace, reason: reason)
            group.count += eventCount(event)
            group.first = min(group.first, first)
            if last >= group.last {
                group.last = last
                group.message = event["message"]?.string ?? event["note"]?.string ?? ""
            }
            groups[key] = group
        }
        return groups.values.sorted { ($0.last, $0.count) > ($1.last, $1.count) }.map { group in
            fields([
                "reason": group.reason, "object": "\(group.kind)/\(group.name)", "namespace": group.namespace, "count": group.count,
                "first": ToolPeriod.iso(group.first), "last": ToolPeriod.iso(group.last), "message": line(group.message),
            ])
        }
    }

    func errors(_ arguments: [String: Value]) async throws -> Any {
        let period = try ToolPeriod.parse(arguments, default: 3600, now: now())
        let (context, api) = try await target(arguments)
        let scopes = try scopes(arguments)
        async let events = all(api, .event, scopes, query: ["fieldSelector": "type=Warning"])
        async let pods = all(api, .pod, scopes)
        async let jobs = all(api, .job, scopes)
        async let nodes = all(api, .node, [nil])
        var answer = Self.errors(events: try await events, pods: try await pods, jobs: try await jobs, nodes: try await nodes, period: period)
        answer["context"] = context.name

        // The crashed containers' last lines, a few of them.
        let crashed = Self.troubles(try await pods, period: period).filter(\.crashed).prefix(8)
        if !crashed.isEmpty, var rows = answer["containers"] as? [[String: Any]] {
            let tails = await withTaskGroup(of: (String, String?).self) { group in
                for trouble in crashed {
                    group.addTask {
                        var query = ["container": trouble.container, "tailLines": "15", "limitBytes": "20000"]
                        if trouble.previous { query["previous"] = "true" }
                        let text = try? await api.text(Resource.pod.path(of: trouble.pod, namespace: trouble.namespace) + "/log", query)
                        return ("\(trouble.namespace)/\(trouble.pod)/\(trouble.container)", text)
                    }
                }
                var tails: [String: String] = [:]
                for await (key, text) in group { if let text { tails[key] = text } }
                return tails
            }
            for index in rows.indices {
                let key = "\(rows[index]["namespace"] as? String ?? "")/\(rows[index]["pod"] as? String ?? "")/\(rows[index]["container"] as? String ?? "")"
                guard let tail = tails[key] else { continue }
                let lines = tail.split(separator: "\n", omittingEmptySubsequences: true).suffix(15).map { Self.line(String($0), 400) ?? "" }
                if !lines.isEmpty { rows[index]["log_tail"] = lines }
            }
            answer["containers"] = rows
        }
        return answer
    }

    static func errors(events: [JSONNode], pods: [JSONNode], jobs: [JSONNode], nodes: [JSONNode], period: ToolPeriod) -> [String: Any] {
        var answer: [String: Any] = ["period": period.json]
        let warnings = groupedWarnings(events, period: period)
        answer["warnings"] = Array(warnings.prefix(50))
        if warnings.count > 50 { answer["warnings_note"] = "\(warnings.count - 50) more groups; give namespace or a shorter period, or kube_events with a reason." }
        if period.duration > 3600 { answer["events_note"] = "Kubernetes keeps events about an hour by default: older warnings may be gone." }

        let troubles = troubles(pods, period: period)
        answer["containers"] = troubles.prefix(40).map { trouble in
            fields([
                "namespace": trouble.namespace, "pod": trouble.pod, "container": trouble.container.isEmpty ? nil : trouble.container,
                "state": trouble.state, "message": trouble.message, "restarts": trouble.restarts > 0 ? trouble.restarts : nil,
                "last_termination": trouble.reason == nil && trouble.exitCode == nil ? nil
                    : fields(["reason": trouble.reason, "exit_code": trouble.exitCode, "finished": trouble.finished.map(ToolPeriod.iso)]),
                "in_period": trouble.crashed ? true : nil,
            ])
        }

        let failedJobs = jobs.filter { job in
            guard let condition = jobFailed(job) else { return false }
            return date(condition["lastTransitionTime"]?.string).map(period.contains) ?? false
        }
        answer["jobs_failed"] = failedJobs.prefix(30).map(failedJob)

        let nodesDown = nodes.compactMap { node -> [String: Any]? in
            let conditions = node.at("status", "conditions")?.items ?? []
            let bad = conditions.filter { condition in
                let type = condition["type"]?.string ?? ""
                return (type == "Ready") != (condition["status"]?.string == "True")
            }
            guard !bad.isEmpty, bad.contains(where: { date($0["lastTransitionTime"]?.string).map(period.contains) ?? false }) || !KubeKind.nodeReady(node) else { return nil }
            return fields(["node": name(node), "conditions": bad.map { condition in
                fields(["type": condition["type"]?.string, "status": condition["status"]?.string, "since": iso(condition["lastTransitionTime"]?.string),
                        "message": line(condition["message"]?.string, 200)])
            }])
        }
        answer["nodes"] = nodesDown
        if warnings.isEmpty, troubles.isEmpty, failedJobs.isEmpty, nodesDown.isEmpty { answer["summary"] = "Nothing went wrong in this period." }
        return fields(answer.mapValues { Optional($0) })
    }

    // MARK: - kube_top

    func top(_ arguments: [String: Value]) async throws -> Any {
        let (context, api) = try await target(arguments)
        let what = Self.text(arguments, "what").lowercased()
        let byMemory = Self.text(arguments, "sort").lowercased() == "memory"
        let limit = min(max(arguments["limit"]?.intValue ?? 20, 1), 100)
        var answer: [String: Any] = ["context": context.name, "sorted_by": byMemory ? "memory" : "cpu"]
        let nodeMetrics: JSONNode
        do {
            nodeMetrics = try await api.json("/apis/metrics.k8s.io/v1beta1/nodes", [:])
        } catch {
            throw Problem("The cluster has no metrics server (metrics.k8s.io doesn't answer: \(error.localizedDescription)), so what nodes and pods use now isn't known. kube_status and kube_errors still tell how they fare; OOMKilled containers show there.")
        }
        if what != "pods" {
            let nodes = try await all(api, .node, [nil])
            answer["nodes"] = Self.topNodes(nodes, metrics: nodeMetrics, byMemory: byMemory)
        }
        if what != "nodes" {
            let scopes = try scopes(arguments)
            var metrics: [JSONNode] = []
            for scope in scopes {
                let path = scope.map { "/apis/metrics.k8s.io/v1beta1/namespaces/\($0)/pods" } ?? "/apis/metrics.k8s.io/v1beta1/pods"
                metrics += try await api.json(path, [:])["items"]?.items ?? []
            }
            let pods = try await all(api, .pod, scopes, query: ["fieldSelector": "status.phase=Running"])
            let (rows, near) = Self.topPods(pods, metrics: metrics, byMemory: byMemory, limit: limit)
            answer["pods"] = rows
            if !near.isEmpty { answer["near_limits"] = near }
        }
        return answer
    }

    static func percent(_ used: Double, of total: Double) -> String? {
        total > 0 ? "\(Int((used / total * 100).rounded()))%" : nil
    }

    static func topNodes(_ nodes: [JSONNode], metrics: JSONNode, byMemory: Bool) -> [[String: Any]] {
        let usage = KubeKind.usage(of: metrics)
        return nodes.compactMap { node -> (Double, [String: Any])? in
            guard let used = usage["/\(name(node))"] else { return nil }
            let cpu = node.at("status", "allocatable", "cpu")?.string.flatMap(KubeUsage.quantity) ?? 0
            let memory = node.at("status", "allocatable", "memory")?.string.flatMap(KubeUsage.quantity) ?? 0
            return (byMemory ? used.bytes : used.millicores, fields([
                "node": name(node), "cpu": used.cpu, "cpu_of_allocatable": percent(used.millicores / 1000, of: cpu),
                "memory": used.memory, "memory_of_allocatable": percent(used.bytes, of: memory),
                "ready": KubeKind.nodeReady(node) ? nil : false,
            ]))
        }.sorted { $0.0 > $1.0 }.map(\.1)
    }

    /// The busiest pods, and every pod with a container near its memory limit (90%: the next OOMKill) or at its CPU
    /// limit (95%).
    static func topPods(_ pods: [JSONNode], metrics: [JSONNode], byMemory: Bool, limit: Int) -> (rows: [[String: Any]], near: [[String: Any]]) {
        var used: [String: [String: KubeUsage]] = [:]
        for item in metrics {
            let key = "\(namespace(item))/\(name(item))"
            for container in item["containers"]?.items ?? [] {
                let usage = container["usage"]
                used[key, default: [:]][container["name"]?.string ?? ""] = KubeUsage(
                    millicores: (usage?["cpu"]?.string.flatMap(KubeUsage.quantity) ?? 0) * 1000, bytes: usage?["memory"]?.string.flatMap(KubeUsage.quantity) ?? 0)
            }
        }
        var rows: [(Double, [String: Any])] = []
        var near: [[String: Any]] = []
        for pod in pods {
            guard let containers = used["\(namespace(pod))/\(name(pod))"] else { continue }
            let specs = pod.at("spec", "containers")?.items ?? []
            func amount(_ field: String, _ key: String) -> Double? {
                let amounts = specs.map { $0.at("resources", field, key)?.string.flatMap(KubeUsage.quantity) }
                guard !amounts.isEmpty, amounts.allSatisfy({ $0 != nil }) else { return nil }
                return amounts.reduce(0) { $0 + ($1 ?? 0) }
            }
            let cpu = containers.values.reduce(0) { $0 + $1.millicores } / 1000
            let memory = containers.values.reduce(0) { $0 + $1.bytes }
            let cpuLimit = amount("limits", "cpu")
            let memoryLimit = amount("limits", "memory")
            var flags: [String] = []
            for spec in specs {
                guard let name = spec["name"]?.string, let use = containers[name] else { continue }
                if let limit = spec.at("resources", "limits", "memory")?.string.flatMap(KubeUsage.quantity), limit > 0, use.bytes / limit >= 0.9 {
                    flags.append("\(name): memory \(use.memory) is \(percent(use.bytes, of: limit) ?? "") of its limit \(KubeUsage.binary(limit))")
                }
                if let limit = spec.at("resources", "limits", "cpu")?.string.flatMap(KubeUsage.quantity), limit > 0, use.millicores / 1000 / limit >= 0.95 {
                    flags.append("\(name): CPU \(use.cpu) is at its limit \(KubeUsage.cores(limit))")
                }
            }
            let row = fields([
                "namespace": namespace(pod), "pod": name(pod),
                "cpu": KubeUsage.cores(cpu), "cpu_request": amount("requests", "cpu").map(KubeUsage.cores), "cpu_limit": cpuLimit.map(KubeUsage.cores),
                "cpu_of_limit": cpuLimit.flatMap { percent(cpu, of: $0) },
                "memory": KubeUsage.binary(memory), "memory_request": amount("requests", "memory").map(KubeUsage.binary),
                "memory_limit": memoryLimit.map(KubeUsage.binary), "memory_of_limit": memoryLimit.flatMap { percent(memory, of: $0) },
                "flags": flags,
            ])
            rows.append((byMemory ? memory : cpu, row))
            if !flags.isEmpty { near.append(row) }
        }
        return (rows.sorted { $0.0 > $1.0 }.prefix(limit).map(\.1), Array(near.prefix(30)))
    }
}
