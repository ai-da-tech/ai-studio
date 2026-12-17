import Databases
import Foundation
import Kube
import MCP

/// kube_logs, kube_events, kube_get and kube_describe: what a pod said, what happened to objects, and the objects.
extension KubeTools {
    // MARK: - kube_logs

    /// How a line that is an error looks: a level field saying so, Go's klog E and F lines, or the words of one.
    static func looksLikeError(_ line: Substring) -> Bool {
        if let level = line.firstMatch(of: #/(?i)(?:"(?:level|lvl|severity|loglevel)"\s*:\s*"|\b(?:level|lvl|severity)="?)([a-z]+)/#) {
            return ["error", "err", "fatal", "panic", "crit", "critical", "alert", "emerg", "emergency", "severe"].contains(level.output.1.lowercased())
        }
        if line.prefixMatch(of: #/[EF]\d{4} /#) != nil { return true }
        if line.prefixMatch(of: #/[IWD]\d{4} /#) != nil { return false }
        if line.prefixMatch(of: #/\s+at [\w$.<>]+\(|Caused by: |Traceback \(most recent call last\)|goroutine \d+ \[/#) != nil { return true }
        return line.firstMatch(of: #/(?i:\b(?:error|errors|exception|fatal|panic|panicked|critical|severe|unhandled|traceback|segmentation fault|out of memory)\b)|(?:^|[^\w])[A-Z]\w*(?:Error|Exception)\b|\[(?:ERROR|FATAL|CRIT)\]/#) != nil
    }

    /// The pods a log is read from: one pod, or the pods of the workload a `kind/name` names.
    func logPods(_ api: API, name given: String, arguments: [String: Value]) async throws -> (title: String, pods: [JSONNode]) {
        let parts = given.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].lowercased() != "pod", parts[0].lowercased() != "pods", parts[0].lowercased() != "po" else {
            let name = parts.last ?? given
            return ("pod/\(name)", [try await object(api, .pod, name: name, arguments: arguments)])
        }
        let resource = try await resource(parts[0], api: api)
        var owner = try await object(api, resource, name: parts[1], arguments: arguments)
        let namespace = Self.namespace(owner)
        if resource.plural == "cronjobs" {
            // A cronjob's last job.
            let jobs = try await all(api, .job, [namespace]).filter { Self.owner($0)?.kind == "CronJob" && Self.owner($0)?.name == parts[1] }
            guard let newest = jobs.max(by: { ($0.at("metadata", "creationTimestamp")?.string ?? "") < ($1.at("metadata", "creationTimestamp")?.string ?? "") }) else {
                throw Problem("CronJob \(parts[1]) has no jobs now.")
            }
            owner = newest
        }
        guard let selector = Self.selector(owner.at("spec", "selector")) else {
            throw Problem("\(resource.kind) \(parts[1]) selects no pods by labels: give a pod's name.")
        }
        let pods = try await all(api, .pod, [namespace], query: ["labelSelector": selector])
        guard !pods.isEmpty else { throw Problem("\(resource.kind) \(parts[1]) has no pods now.") }
        return ("\(resource.plural.dropLast())/\(parts[1])", pods.sorted { Self.name($0) < Self.name($1) })
    }

    /// A label selector as the API takes it, from its matchLabels and matchExpressions.
    static func selector(_ node: JSONNode?) -> String? {
        guard let node else { return nil }
        var parts = (node["matchLabels"]?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }
        for expression in node["matchExpressions"]?.items ?? [] {
            guard let key = expression["key"]?.string else { continue }
            let values = (expression["values"]?.items ?? []).compactMap(\.string).joined(separator: ",")
            switch expression["operator"]?.string {
            case "In": parts.append("\(key) in (\(values))")
            case "NotIn": parts.append("\(key) notin (\(values))")
            case "Exists": parts.append(key)
            case "DoesNotExist": parts.append("!\(key)")
            default: continue
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }

    func logs(_ arguments: [String: Value]) async throws -> Any {
        let given = Self.text(arguments, "name")
        guard !given.isEmpty else { throw Problem("Give the pod's name, or a workload as deployment/name.") }
        let hasPeriod = !Self.text(arguments, "since").isEmpty || !Self.text(arguments, "until").isEmpty
        let period = hasPeriod ? try ToolPeriod.parse(arguments, now: now()) : nil
        let grep = Self.text(arguments, "grep")
        let pattern: Regex<AnyRegexOutput>?
        do { pattern = grep.isEmpty ? nil : try Regex(grep).ignoresCase() } catch { throw Problem("grep isn't a regular expression: \(error.localizedDescription)") }
        let errorsOnly = arguments["errors_only"]?.boolValue ?? false
        let previous = arguments["previous"]?.boolValue ?? false
        let tail = min(max(arguments["tail"]?.intValue ?? 200, 1), 2000)
        let wanted = Self.text(arguments, "container")
        let (_, api) = try await target(arguments)
        let (title, allPods) = try await logPods(api, name: given, arguments: arguments)
        let pods = Array(allPods.prefix(10))

        // Each pod's containers, or the one asked.
        var streams: [(pod: String, namespace: String, container: String)] = []
        for pod in pods {
            let names = (pod.at("spec", "containers")?.items ?? []).compactMap { $0["name"]?.string }
            if !wanted.isEmpty {
                if names.contains(wanted) || (pod.at("spec", "initContainers")?.items ?? []).contains(where: { $0["name"]?.string == wanted }) {
                    streams.append((Self.name(pod), Self.namespace(pod), wanted))
                }
            } else {
                streams += names.prefix(5).map { (Self.name(pod), Self.namespace(pod), $0) }
            }
        }
        guard !streams.isEmpty else {
            throw Problem("No container \(wanted) in \(title). It has: \(Set(pods.flatMap { ($0.at("spec", "containers")?.items ?? []).compactMap { $0["name"]?.string } }).sorted().joined(separator: ", ")).")
        }
        let filtering = pattern != nil || errorsOnly
        let marked = streams.count > 1
        var query = ["timestamps": "true", "limitBytes": "4000000", "tailLines": String(filtering ? 20_000 : tail)]
        if let period { query["sinceTime"] = ToolPeriod.iso(period.start) }
        if previous { query["previous"] = "true" }

        // Each stream's text, or why it couldn't be read.
        let read = await withTaskGroup(of: (Int, String, Bool).self) { group in
            for (index, stream) in streams.enumerated() {
                var query = query
                query["container"] = stream.container
                group.addTask {
                    do {
                        return (index, try await api.text(Resource.pod.path(of: stream.pod, namespace: stream.namespace) + "/log", query), true)
                    } catch {
                        return (index, (error as? KubeClient.Failure)?.message ?? error.localizedDescription, false)
                    }
                }
            }
            var read: [Int: (text: String, ok: Bool)] = [:]
            for await (index, text, ok) in group { read[index] = (text, ok) }
            return read
        }

        var lines: [(time: Date?, order: Int, text: String)] = []
        var notes: [String] = []
        var total = 0
        for (index, stream) in streams.enumerated() {
            let mark = marked ? "[\(pods.count > 1 ? stream.pod + "/" : "")\(stream.container)] " : ""
            guard let entry = read[index] else { continue }
            let text = entry.text
            if entry.ok {
                for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    total += 1
                    var time: Date?
                    var body = raw
                    if let space = raw.firstIndex(of: " "), let stamp = Self.date(String(raw[..<space])) {
                        time = stamp
                        body = raw[raw.index(after: space)...]
                    }
                    if let period, let time, time > period.end { continue }
                    if errorsOnly, !Self.looksLikeError(body) { continue }
                    if let pattern, body.firstMatch(of: pattern) == nil { continue }
                    var shown = time.map { ToolPeriod.iso($0) + " " } ?? ""
                    shown += mark
                    shown += body.count > 2000 ? body.prefix(2000) + "…" : body
                    lines.append((time, lines.count, shown))
                }
            } else {
                notes.append("\(stream.pod)/\(stream.container): \(text)")
            }
        }
        if marked { lines.sort { ($0.time ?? .distantPast, $0.order) < ($1.time ?? .distantPast, $1.order) } }
        let matched = lines.count
        var kept = Array(lines.suffix(tail).map(\.text))
        // The newest lines within the answer's size; the oldest go first.
        var size = kept.reduce(0) { $0 + $1.count + 1 }
        var dropped = 0
        while size > ToolOutput.limit - 1500, kept.count > 1 {
            size -= kept.removeFirst().count + 1
            dropped += 1
        }
        var head = "Logs of \(title)"
        if let namespace = pods.first.map(Self.namespace) { head += " in \(namespace)" }
        if allPods.count > pods.count { head += ", \(pods.count) of its \(allPods.count) pods" } else if pods.count > 1 { head += ", \(pods.count) pods" }
        if previous { head += ", previous containers" }
        if let period { head += ", \(period.description)" }
        var filters: [String] = []
        if errorsOnly { filters.append("errors only") }
        if !grep.isEmpty { filters.append("matching \(grep)") }
        head += filtering ? ": \(kept.count) of \(matched) lines \(filters.joined(separator: ", ")) (of \(total) read)" : ": \(kept.count) of \(total) lines"
        if matched > kept.count { head += "; older ones left out — narrow the period or raise tail" }
        if dropped > 0 { head += " (\(dropped) more cut to keep the answer small)" }
        var text = head + "\n" + (kept.isEmpty ? "(no lines)" : kept.joined(separator: "\n"))
        if !notes.isEmpty { text += "\nNot read: " + notes.joined(separator: "; ") }
        return text
    }

    // MARK: - kube_events

    func events(_ arguments: [String: Value]) async throws -> Any {
        let period = try ToolPeriod.parse(arguments, default: 3600, now: now())
        let (context, api) = try await target(arguments)
        var selectors: [String] = []
        let type = Self.text(arguments, "type")
        if !type.isEmpty { selectors.append("type=\(type.prefix(1).uppercased() + type.dropFirst().lowercased())") }
        let reason = Self.text(arguments, "reason")
        if !reason.isEmpty { selectors.append("reason=\(reason)") }
        let kind = Self.text(arguments, "kind")
        if !kind.isEmpty {
            // As the API names kinds: Pod, not pods.
            let named = Resource.builtIn.first { $0.matches(kind.lowercased()) }?.kind ?? kind
            selectors.append("involvedObject.kind=\(named)")
        }
        let name = Self.text(arguments, "name")
        if !name.isEmpty { selectors.append("involvedObject.name=\(name)") }
        let limit = min(max(arguments["limit"]?.intValue ?? 100, 1), 300)
        let events = try await all(api, .event, try scopes(arguments), query: selectors.isEmpty ? [:] : ["fieldSelector": selectors.joined(separator: ",")])
        let inPeriod = events.compactMap { event -> (Date, JSONNode)? in
            guard let last = Self.eventLast(event), last >= period.start, (Self.eventFirst(event) ?? last) <= period.end else { return nil }
            return (last, event)
        }.sorted { $0.0 > $1.0 }
        var answer: [String: Any] = ["context": context.name, "period": period.json]
        answer["events"] = inPeriod.prefix(limit).map { last, event in
            let object = Self.involved(event)
            let first = Self.eventFirst(event)
            return Self.fields([
                "last": ToolPeriod.iso(last), "first": first.flatMap { $0 < last.addingTimeInterval(-1) ? ToolPeriod.iso($0) : nil },
                "type": event["type"]?.string, "reason": event["reason"]?.string, "object": "\(object.kind)/\(object.name)", "namespace": object.namespace,
                "count": Self.eventCount(event) > 1 ? Self.eventCount(event) : nil,
                "message": Self.line(event["message"]?.string ?? event["note"]?.string, 400),
                "source": event.at("source", "component")?.string ?? event["reportingComponent"]?.string,
            ])
        }
        if inPeriod.count > limit { answer["note"] = "\(inPeriod.count - limit) older events left out; narrow the period or filter." }
        if inPeriod.isEmpty { answer["note"] = "No events in this period. Kubernetes keeps events about an hour by default." }
        return answer
    }

    // MARK: - kube_get

    func get(_ arguments: [String: Value]) async throws -> Any {
        let (context, api) = try await target(arguments)
        let resource = try await resource(Self.text(arguments, "kind"), api: api)
        let name = Self.text(arguments, "name")
        if !name.isEmpty {
            let object = Self.shown(try await object(api, resource, name: name, arguments: arguments), kind: resource.kind)
            return Self.text(arguments, "format").lowercased() == "json" ? object.json : KubeYAMLWriter.yaml(object)
        }
        let limit = min(max(arguments["limit"]?.intValue ?? 50, 1), 500)
        var query: [String: String] = [:]
        let labels = Self.text(arguments, "label_selector")
        if !labels.isEmpty { query["labelSelector"] = labels }
        let fields = Self.text(arguments, "field_selector")
        if !fields.isEmpty { query["fieldSelector"] = fields }
        let (items, more) = try await list(api, resource, try scopes(arguments), query: query, cap: limit)
        let now = self.now()
        var answer: [String: Any] = ["context": context.name, "kind": resource.kind, "count": items.count]
        answer["items"] = items.map { Self.row($0, resource: resource, now: now) }
        if more { answer["note"] = "More than \(limit); give a namespace, a selector or a higher limit." }
        return answer
    }

    /// The object as an agent reads it: without managedFields, kubectl's last-applied copy (a Secret's has its
    /// values), and a Secret's values — its keys stay.
    static func shown(_ object: JSONNode, kind: String) -> JSONNode {
        guard case .object(var fields) = object else { return object }
        let secret = kind == "Secret" || object["kind"]?.string == "Secret"
        if let index = fields.firstIndex(where: { $0.key == "metadata" }), case .object(var metadata) = fields[index].value {
            metadata.removeAll { $0.key == "managedFields" }
            if let at = metadata.firstIndex(where: { $0.key == "annotations" }), case .object(var annotations) = metadata[at].value {
                annotations.removeAll { $0.key == "kubectl.kubernetes.io/last-applied-configuration" }
                // A Secret's annotations may copy its values too (Helm's, other tools'): their names only.
                if secret { annotations = annotations.map { JSONNode.Field(key: $0.key, value: .string("(hidden)")) } }
                if annotations.isEmpty { metadata.remove(at: at) } else { metadata[at] = JSONNode.Field(key: "annotations", value: .object(annotations)) }
            }
            fields[index] = JSONNode.Field(key: "metadata", value: .object(metadata))
        }
        if secret {
            fields = fields.map { field in
                guard field.key == "data" || field.key == "stringData", case .object(let values) = field.value else { return field }
                return JSONNode.Field(key: field.key, value: .object(values.map { JSONNode.Field(key: $0.key, value: .string("(hidden)")) }))
            }
        }
        return .object(fields)
    }

    /// One object in a list: its name and what matters for its kind.
    static func row(_ object: JSONNode, resource: Resource, now: Date) -> [String: Any] {
        let status = object["status"]
        let spec = object["spec"]
        var row: [String: Any?] = ["name": name(object), "namespace": namespace(object), "age": KubeKind.age(object.at("metadata", "creationTimestamp")?.string, now: now)]
        switch resource.plural {
        case "pods":
            let pod = podRow(object, status: KubeKind.podStatus(object).0, now: now)
            row.merge(pod.mapValues { Optional($0) }) { current, _ in current }
            row["pod"] = nil
            row["ip"] = status?["podIP"]?.string
        case "deployments", "statefulsets", "replicasets":
            let health = KubeKind.workloadHealth(object, kind: resource.plural)
            row["ready"] = "\(health.ready)/\(health.desired)"
            row["up_to_date"] = status?["updatedReplicas"]?.int
            row["images"] = images(spec?.at("template", "spec"))
        case "daemonsets":
            let health = KubeKind.workloadHealth(object, kind: "daemonsets")
            row["ready"] = "\(health.ready)/\(health.desired)"
            row["images"] = images(spec?.at("template", "spec"))
        case "jobs":
            row["completions"] = "\(status?["succeeded"]?.int ?? 0)/\(spec?["completions"]?.int ?? 1)"
            row["status"] = jobFailed(object) != nil ? "Failed" : status?["completionTime"] != nil ? "Complete" : (status?["active"]?.int ?? 0) > 0 ? "Running" : "Pending"
            row["cronjob"] = owner(object).flatMap { $0.kind == "CronJob" ? $0.name : nil }
        case "cronjobs":
            row["schedule"] = spec?["schedule"]?.string
            row["suspended"] = spec?["suspend"] == .bool(true) ? true : nil
            row["last_schedule"] = iso(status?["lastScheduleTime"]?.string)
            row["last_success"] = iso(status?["lastSuccessfulTime"]?.string)
            row["active"] = status?["active"]?.items.count
        case "services":
            row["type"] = spec?["type"]?.string
            row["cluster_ip"] = spec?["clusterIP"]?.string
            row["ports"] = (spec?["ports"]?.items ?? []).map(port).joined(separator: ", ")
            row["selector"] = (spec?["selector"]?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }.joined(separator: ",")
        case "ingresses":
            row["hosts"] = (spec?["rules"]?.items ?? []).compactMap { $0["host"]?.string }.joined(separator: ", ")
            row["class"] = spec?["ingressClassName"]?.string
        case "nodes":
            row["status"] = ([KubeKind.nodeReady(object) ? "Ready" : "NotReady"]
                             + (status?["conditions"]?.items ?? []).filter { $0["type"]?.string != "Ready" && $0["status"]?.string == "True" }.compactMap { $0["type"]?.string }
                             + (spec?["unschedulable"] == .bool(true) ? ["SchedulingDisabled"] : [])).joined(separator: ", ")
            row["version"] = status?.at("nodeInfo", "kubeletVersion")?.string
            row["roles"] = (object.at("metadata", "labels")?.fields ?? []).compactMap { $0.key.hasPrefix("node-role.kubernetes.io/") ? String($0.key.dropFirst(24)) : nil }.joined(separator: ",")
        case "persistentvolumeclaims":
            row["phase"] = status?["phase"]?.string
            row["capacity"] = status?.at("capacity", "storage")?.string
            row["storage_class"] = spec?["storageClassName"]?.string
            row["volume"] = spec?["volumeName"]?.string
        case "persistentvolumes":
            row["phase"] = status?["phase"]?.string
            row["capacity"] = spec?.at("capacity", "storage")?.string
            row["claim"] = spec?["claimRef"].map { "\($0["namespace"]?.string ?? "")/\($0["name"]?.string ?? "")" }
        case "secrets":
            row["type"] = object["type"]?.string
            row["keys"] = ((object["data"]?.fields ?? []) + (object["stringData"]?.fields ?? [])).map(\.key)
        case "configmaps":
            row["keys"] = ((object["data"]?.fields ?? []) + (object["binaryData"]?.fields ?? [])).map(\.key)
        case "events":
            let involved = involved(object)
            row["type"] = object["type"]?.string
            row["reason"] = object["reason"]?.string
            row["object"] = "\(involved.kind)/\(involved.name)"
            row["last"] = eventLast(object).map(ToolPeriod.iso)
            row["count"] = eventCount(object)
            row["message"] = line(object["message"]?.string)
        case "namespaces":
            row["phase"] = status?["phase"]?.string
        case "horizontalpodautoscalers":
            row["target"] = spec?["scaleTargetRef"].map { "\($0["kind"]?.string ?? "")/\($0["name"]?.string ?? "")" }
            row["replicas"] = "\(status?["currentReplicas"]?.int ?? 0) (\(spec?["minReplicas"]?.int ?? 1)–\(spec?["maxReplicas"]?.int ?? 0))"
        default:
            for column in resource.columns where column.type != "date" {
                row[column.name.lowercased().replacingOccurrences(of: " ", with: "_")] = KubeJSONPath.value(column.jsonPath, in: object)
            }
        }
        return fields(row)
    }

    static func images(_ podSpec: JSONNode?) -> String? {
        let images = (podSpec?["containers"]?.items ?? []).compactMap { $0["image"]?.string }
        return images.isEmpty ? nil : images.joined(separator: ", ")
    }

    static func port(_ port: JSONNode) -> String {
        var text = "\(port["port"]?.string ?? "")/\(port["protocol"]?.string ?? "TCP")"
        if let target = port["targetPort"]?.string, target != port["port"]?.string { text += "→\(target)" }
        if let node = port["nodePort"]?.string { text += " (node \(node))" }
        if let name = port["name"]?.string { text = "\(name) " + text }
        return text
    }

    // MARK: - kube_describe

    func describe(_ arguments: [String: Value]) async throws -> Any {
        let (_, api) = try await target(arguments)
        let resource = try await resource(Self.text(arguments, "kind"), api: api)
        let object = try await object(api, resource, name: Self.text(arguments, "name"), arguments: arguments)
        let name = Self.name(object)
        let namespace = Self.namespace(object)
        let now = self.now()
        var answer = Self.describe(object, resource: resource, now: now)

        // What belongs to it: a workload's pods, a cronjob's jobs, a node's pods not well, a service's endpoints.
        switch resource.plural {
        case "deployments", "statefulsets", "daemonsets", "replicasets", "jobs":
            if let selector = Self.selector(object.at("spec", "selector")) {
                let pods = try await all(api, .pod, [namespace], query: ["labelSelector": selector])
                answer["pods"] = pods.prefix(30).map { Self.podRow($0, status: KubeKind.podStatus($0).0, now: now) }
            }
        case "cronjobs":
            let jobs = try await all(api, .job, [namespace]).filter { Self.owner($0)?.kind == "CronJob" && Self.owner($0)?.name == name }
                .sorted { ($0.at("metadata", "creationTimestamp")?.string ?? "") > ($1.at("metadata", "creationTimestamp")?.string ?? "") }
            answer["jobs"] = jobs.prefix(5).map { Self.row($0, resource: .job, now: now) }
        case "nodes":
            let pods = try await all(api, .pod, [nil], query: ["fieldSelector": "spec.nodeName=\(name)"])
            answer["pods"] = pods.count
            let troubled = pods.compactMap { pod -> [String: Any]? in
                let (status, tone) = KubeKind.podStatus(pod)
                guard tone == .failure || tone == .warning else { return nil }
                return Self.podRow(pod, status: status, now: now).merging(["namespace": Self.namespace(pod)]) { $1 }
            }
            if !troubled.isEmpty { answer["pods_not_ok"] = Array(troubled.prefix(30)) }
        case "services":
            if let endpoints = try? await api.json("/api/v1/namespaces/\(namespace)/endpoints/\(name)", [:]) {
                let subsets = endpoints["subsets"]?.items ?? []
                answer["endpoints"] = Self.fields([
                    "ready": subsets.flatMap { $0["addresses"]?.items ?? [] }.compactMap { $0["ip"]?.string },
                    "not_ready": subsets.flatMap { $0["notReadyAddresses"]?.items ?? [] }.compactMap { $0["ip"]?.string },
                ])
            }
        default:
            break
        }

        // Its events, newest first: by kind and name, as kubectl describe finds them.
        var selector = "involvedObject.name=\(name),involvedObject.kind=\(resource.kind)"
        if resource.namespaced { selector += ",involvedObject.namespace=\(namespace)" }
        let events = (try? await all(api, .event, resource.namespaced ? [namespace] : [nil], query: ["fieldSelector": selector])) ?? []
        answer["events"] = events.compactMap { event in Self.eventLast(event).map { ($0, event) } }.sorted { $0.0 > $1.0 }.prefix(20).map { last, event in
            Self.fields(["last": ToolPeriod.iso(last), "type": event["type"]?.string, "reason": event["reason"]?.string,
                         "count": Self.eventCount(event) > 1 ? Self.eventCount(event) : nil, "message": Self.line(event["message"]?.string, 400)])
        }
        return Self.fields(answer.mapValues { Optional($0) })
    }

    static func describe(_ object: JSONNode, resource: Resource, now: Date) -> [String: Any] {
        let metadata = object["metadata"]
        let spec = object["spec"]
        let status = object["status"]
        let annotations = (metadata?["annotations"]?.fields ?? []).filter { $0.key != "kubectl.kubernetes.io/last-applied-configuration" }
        var answer: [String: Any?] = [
            "kind": resource.kind, "name": name(object), "namespace": namespace(object),
            "created": iso(metadata?["creationTimestamp"]?.string), "age": KubeKind.age(metadata?["creationTimestamp"]?.string, now: now),
            "labels": (metadata?["labels"]?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" },
            "annotations": resource.kind == "Secret" ? annotations.map(\.key) : annotations.map { "\($0.key)=\(line($0.value.string ?? $0.value.json, 200) ?? "")" },
            "controlled_by": owner(object).map { "\($0.kind)/\($0.name)" },
            "deleting": metadata?["deletionTimestamp"] != nil ? iso(metadata?["deletionTimestamp"]?.string) : nil,
        ]
        func conditions(_ all: Bool = false) -> [[String: Any]] {
            (status?["conditions"]?.items ?? []).filter { all || $0["status"]?.string != "True" || ["Failed", "ReplicaFailure"].contains($0["type"]?.string ?? "") }.map { condition in
                fields(["type": condition["type"]?.string, "status": condition["status"]?.string, "reason": condition["reason"]?.string,
                        "message": line(condition["message"]?.string, 300), "since": iso(condition["lastTransitionTime"]?.string)])
            }
        }
        switch resource.plural {
        case "pods":
            answer["status"] = KubeKind.podStatus(object).0
            answer["node"] = spec?["nodeName"]?.string
            answer["ip"] = status?["podIP"]?.string
            answer["qos"] = status?["qosClass"]?.string
            answer["started"] = iso(status?["startTime"]?.string)
            answer["conditions_not_true"] = conditions()
            answer["message"] = line(status?["message"]?.string)
            let statuses = containerStatuses(object)
            func container(_ spec: JSONNode, initial: Bool) -> [String: Any] {
                let name = spec["name"]?.string ?? ""
                let state = statuses.first { $0["name"]?.string == name }
                var shown: String?
                if let running = state?.at("state", "running") {
                    shown = "running since \(iso(running["startedAt"]?.string) ?? "?")"
                } else if let waiting = state?.at("state", "waiting") {
                    shown = "waiting: \(waiting["reason"]?.string ?? "")" + (line(waiting["message"]?.string, 200).map { " — \($0)" } ?? "")
                } else if let ended = state?.at("state", "terminated") {
                    shown = "terminated: \(ended["reason"]?.string ?? "") exit \(ended["exitCode"]?.string ?? "?") at \(iso(ended["finishedAt"]?.string) ?? "?")"
                }
                let last = state?.at("lastState", "terminated")
                func resources(_ field: String) -> String? {
                    let values = (spec.at("resources", field)?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }
                    return values.isEmpty ? nil : values.joined(separator: ",")
                }
                return fields([
                    "name": name, "init": initial ? true : nil, "image": spec["image"]?.string, "state": shown,
                    "ready": state?["ready"] == .bool(false) && !initial ? false : nil, "restarts": (state?["restartCount"]?.int ?? 0) > 0 ? state?["restartCount"]?.int : nil,
                    "last_termination": last.map { fields(["reason": $0["reason"]?.string, "exit_code": $0["exitCode"]?.int, "finished": iso($0["finishedAt"]?.string),
                                                           "message": line($0["message"]?.string, 300)]) },
                    "requests": resources("requests"), "limits": resources("limits"),
                    "ports": (spec["ports"]?.items ?? []).map { "\($0["containerPort"]?.string ?? "")/\($0["protocol"]?.string ?? "TCP")" }.joined(separator: ", "),
                ])
            }
            answer["containers"] = (spec?["initContainers"]?.items ?? []).map { container($0, initial: true) }
                + (spec?["containers"]?.items ?? []).map { container($0, initial: false) }
        case "deployments", "statefulsets", "daemonsets", "replicasets":
            let health = KubeKind.workloadHealth(object, kind: resource.plural)
            answer["replicas"] = fields(["ready": "\(health.ready)/\(health.desired)", "updated": status?["updatedReplicas"]?.int ?? status?["updatedNumberScheduled"]?.int,
                                         "available": status?["availableReplicas"]?.int ?? status?["numberAvailable"]?.int,
                                         "unavailable": status?["unavailableReplicas"]?.int ?? status?["numberUnavailable"]?.int])
            answer["strategy"] = spec?.at("strategy", "type")?.string ?? spec?.at("updateStrategy", "type")?.string
            answer["selector"] = selector(spec?["selector"])
            answer["images"] = images(spec?.at("template", "spec"))
            answer["conditions"] = conditions(true)
        case "jobs":
            answer["completions"] = "\(status?["succeeded"]?.int ?? 0)/\(spec?["completions"]?.int ?? 1)"
            answer["active"] = status?["active"]?.int
            answer["failed"] = status?["failed"]?.int
            answer["backoff_limit"] = spec?["backoffLimit"]?.int
            answer["started"] = iso(status?["startTime"]?.string)
            answer["completed"] = iso(status?["completionTime"]?.string)
            answer["conditions"] = conditions(true)
            answer["images"] = images(spec?.at("template", "spec"))
        case "cronjobs":
            answer["schedule"] = spec?["schedule"]?.string
            answer["suspended"] = spec?["suspend"] == .bool(true) ? true : nil
            answer["last_schedule"] = iso(status?["lastScheduleTime"]?.string)
            answer["last_success"] = iso(status?["lastSuccessfulTime"]?.string)
            answer["images"] = images(spec?.at("jobTemplate", "spec", "template", "spec"))
        case "nodes":
            answer["conditions"] = conditions(true)
            answer["unschedulable"] = spec?["unschedulable"] == .bool(true) ? true : nil
            answer["taints"] = (spec?["taints"]?.items ?? []).map { "\($0["key"]?.string ?? "")=\($0["value"]?.string ?? ""):\($0["effect"]?.string ?? "")" }
            answer["capacity"] = fields(["cpu": status?.at("capacity", "cpu")?.string, "memory": status?.at("capacity", "memory")?.string, "pods": status?.at("capacity", "pods")?.string])
            answer["allocatable"] = fields(["cpu": status?.at("allocatable", "cpu")?.string, "memory": status?.at("allocatable", "memory")?.string,
                                            "pods": status?.at("allocatable", "pods")?.string])
            answer["info"] = fields(["kubelet": status?.at("nodeInfo", "kubeletVersion")?.string, "os": status?.at("nodeInfo", "osImage")?.string,
                                     "runtime": status?.at("nodeInfo", "containerRuntimeVersion")?.string])
            answer["addresses"] = (status?["addresses"]?.items ?? []).map { "\($0["type"]?.string ?? ""): \($0["address"]?.string ?? "")" }
        case "services":
            answer["type"] = spec?["type"]?.string
            answer["cluster_ip"] = spec?["clusterIP"]?.string
            answer["external"] = (status?.at("loadBalancer", "ingress")?.items ?? []).compactMap { $0["ip"]?.string ?? $0["hostname"]?.string }
            answer["ports"] = (spec?["ports"]?.items ?? []).map(port)
            answer["selector"] = (spec?["selector"]?.fields ?? []).map { "\($0.key)=\($0.value.string ?? "")" }.joined(separator: ",")
        case "persistentvolumeclaims":
            answer["phase"] = status?["phase"]?.string
            answer["capacity"] = status?.at("capacity", "storage")?.string
            answer["requested"] = spec?.at("resources", "requests", "storage")?.string
            answer["access_modes"] = (spec?["accessModes"]?.items ?? []).compactMap(\.string)
            answer["storage_class"] = spec?["storageClassName"]?.string
            answer["volume"] = spec?["volumeName"]?.string
        case "secrets":
            answer["type"] = object["type"]?.string
            answer["keys"] = ((object["data"]?.fields ?? []) + (object["stringData"]?.fields ?? [])).map(\.key)
        case "configmaps":
            answer["keys"] = ((object["data"]?.fields ?? []) + (object["binaryData"]?.fields ?? [])).map { field in
                "\(field.key) (\(field.value.string?.count ?? 0) characters)"
            }
        default:
            let shown = shown(object, kind: resource.kind)
            answer["spec"] = shown["spec"].map { KubeYAMLWriter.yaml($0) }
            answer["status"] = shown["status"].map { KubeYAMLWriter.yaml($0) }
        }
        return fields(answer)
    }
}
