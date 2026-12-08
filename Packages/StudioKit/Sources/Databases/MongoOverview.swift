import Foundation

// A MongoDB's Server page: serverStatus's numbers, the cluster (a sharded cluster's routers, config servers and
// shards with their hosts and data; a replica set's members with state and lag), and currentOp's operations.

extension MongoSession {
    public func overview() async throws -> DatabaseOverview {
        let client = try connected()
        let server = self.server
        var overview = DatabaseOverview(title: (["MongoDB", server?.version].compactMap { $0 }.joined(separator: " "))
            + (server.map { " · " + ($0.topology == "replicaSet" ? "replica set \($0.setName ?? "")" : $0.topology) } ?? ""))
        do {
            let status = try await client.run(["serverStatus": .int32(1), "repl": .int32(1), "metrics": .int32(0), "locks": .int32(0)], database: "admin")
            overview.metrics = Self.metrics(status)
        } catch {
            overview.notes.append("serverStatus: \(error.localizedDescription)")
        }
        switch server?.topology {
        case "sharded":
            await sharded(client, into: &overview)
        case "replicaSet":
            do {
                let status = try await client.run(["replSetGetStatus": .int32(1)], database: "admin")
                overview.nodes = [Self.replicaSet(status)]
            } catch {
                overview.notes.append("replSetGetStatus: \(error.localizedDescription)")
            }
        default:
            break
        }
        do {
            overview.operations = try await operations(client, sharded: server?.topology == "sharded")
        } catch {
            overview.notes.append("currentOp: \(error.localizedDescription)")
        }
        return overview
    }

    /// Stops an operation found by `overview` (killOp; a sharded one by its "shard:opid").
    public func killOperation(_ id: String) async throws {
        let op: BSON = Int64(id).map { .int64($0) } ?? .string(id)
        _ = try await connected().run(["killOp": .int32(1), "op": op], database: "admin")
    }

    static func metrics(_ status: BSON.Document) -> [DatabaseOverview.Metric] {
        typealias Metric = DatabaseOverview.Metric
        var metrics: [Metric] = []
        if let connections = status["connections"]?.document, let current = connections["current"]?.number {
            let available = connections["available"]?.number ?? 0
            let fill = current + available > 0 ? current / (current + available) : nil
            metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(current),
                                  detail: available > 0 ? "of \(OverviewFormat.count(current + available))" : nil,
                                  tone: (fill ?? 0) > 0.8 ? .warning : .normal, fill: fill, amount: current))
            if let active = connections["active"]?.number { metrics.append(Metric("conn.active", "Active", OverviewFormat.count(active), amount: active)) }
        }
        if let memory = status["mem"]?.document, let resident = memory["resident"]?.number {
            metrics.append(Metric("mem.resident", "Memory", OverviewFormat.bytes(resident * 1_048_576),
                                  detail: memory["virtual"]?.number.map { "virtual " + OverviewFormat.bytes($0 * 1_048_576) }, amount: resident * 1_048_576))
        }
        if let cache = status["wiredTiger"]?.document?["cache"]?.document,
           let used = cache["bytes currently in the cache"]?.number, let limit = cache["maximum bytes configured"]?.number, limit > 0 {
            let dirty = cache["tracked dirty bytes in the cache"]?.number
            metrics.append(Metric("mem.cache", "WiredTiger cache", OverviewFormat.bytes(used), detail: "of \(OverviewFormat.bytes(limit))"
                                  + (dirty.map { ", dirty " + OverviewFormat.bytes($0) } ?? ""), tone: used / limit > 0.95 ? .warning : .normal, fill: used / limit, amount: used))
        }
        if let queue = status["globalLock"]?.document?["currentQueue"]?.document, let total = queue["total"]?.number {
            metrics.append(Metric("queue", "Waiting for locks", OverviewFormat.count(total),
                                  detail: "readers \(OverviewFormat.count(queue["readers"]?.number)), writers \(OverviewFormat.count(queue["writers"]?.number))",
                                  tone: total > 0 ? .warning : .normal, amount: total))
        }
        for (key, title) in [("query", "Queries"), ("insert", "Inserts"), ("update", "Updates"), ("delete", "Deletes"), ("getmore", "Get more"), ("command", "Commands")] {
            if let value = status["opcounters"]?.document?[key]?.number {
                metrics.append(Metric("op." + key, title, OverviewFormat.count(value), detail: "since start", counter: value))
            }
        }
        if let network = status["network"]?.document {
            if let value = network["bytesIn"]?.number { metrics.append(Metric("net.in", "Network in", OverviewFormat.bytes(value), detail: "since start", counter: value)) }
            if let value = network["bytesOut"]?.number { metrics.append(Metric("net.out", "Network out", OverviewFormat.bytes(value), detail: "since start", counter: value)) }
        }
        if let uptime = status["uptime"]?.number {
            metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime), detail: status["host"]?.stringValue))
        }
        return metrics
    }

    /// A replica set's members: state, health, how far behind the primary, ping.
    static func replicaSet(_ status: BSON.Document) -> DatabaseOverview.Node {
        let members = status["members"]?.array?.compactMap(\.document) ?? []
        func optime(_ member: BSON.Document) -> Double? {
            if case .date(let ms)? = member["optimeDate"] { return Double(ms) / 1000 }
            return nil
        }
        let primaryTime = members.first { $0["stateStr"]?.stringValue == "PRIMARY" }.flatMap(optime)
        let children = members.map { member -> DatabaseOverview.Node in
            let state = member["stateStr"]?.stringValue ?? "?"
            let healthy = member["health"]?.number == 1
            var details: [String] = []
            if state == "SECONDARY", let primaryTime, let time = optime(member) { details.append("lag \(OverviewFormat.duration(max(0, primaryTime - time)))") }
            if let ping = member["pingMs"]?.number { details.append("ping \(Int(ping)) ms") }
            if let uptime = member["uptime"]?.number { details.append("up \(OverviewFormat.duration(uptime))") }
            if let source = member["syncSourceHost"]?.stringValue, !source.isEmpty { details.append("syncs from \(source)") }
            if let message = member["lastHeartbeatMessage"]?.stringValue, !message.isEmpty { details.append(message) }
            let health: DatabaseOverview.Node.Health = !healthy ? .bad : ["PRIMARY", "SECONDARY", "ARBITER"].contains(state) ? .good : .warning
            let name = member["name"]?.stringValue ?? "?"
            return DatabaseOverview.Node(id: name, name: name, role: state, health: health, details: details)
        }
        let set = status["set"]?.stringValue ?? "replica set"
        let worst: DatabaseOverview.Node.Health = children.contains { $0.health == .bad } ? .bad : children.contains { $0.health == .warning } ? .warning : .good
        return DatabaseOverview.Node(id: set, name: set, role: "replica set", health: worst,
                                     details: ["\(children.count) members"], children: children)
    }

    /// A sharded cluster: its routers (config.mongos), config servers, shards with their hosts and the data each
    /// holds ($shardedDataDistribution), and the balancer.
    private func sharded(_ client: MongoClient, into overview: inout DatabaseOverview) async {
        var nodes: [DatabaseOverview.Node] = []
        if let routers = try? await client.documents(try await client.run(["find": .string("mongos"), "sort": .document(["_id": .int32(1)])], database: "config"),
                                                     database: "config", limit: 100) {
            let now = Date.now.timeIntervalSince1970
            // Routers that stopped long ago stay in config.mongos: only those seen in the last day are listed.
            let children = routers.compactMap { router -> DatabaseOverview.Node? in
                let name = router["_id"]?.stringValue ?? "?"
                var details: [String] = []
                if let version = router["mongoVersion"]?.stringValue { details.append("v\(version)") }
                if let up = router["up"]?.number { details.append("up \(OverviewFormat.duration(up))") }
                var health = DatabaseOverview.Node.Health.unknown
                if case .date(let ms)? = router["ping"] {
                    let ago = now - Double(ms) / 1000
                    if ago > 86_400 { return nil }
                    details.append("seen \(OverviewFormat.duration(ago)) ago")
                    health = ago < 120 ? .good : .warning
                }
                return DatabaseOverview.Node(id: "mongos:" + name, name: name, role: "mongos", health: health, details: details)
            }
            nodes.append(DatabaseOverview.Node(id: "routers", name: "Routers", role: "mongos",
                                               health: children.contains { $0.health == .good } ? .good : .warning,
                                               details: ["\(children.count)"], children: children))
        }
        var sizes: [String: (bytes: Double, documents: Double)] = [:]
        if let distribution = try? await client.documents(try await client.run(["aggregate": .int32(1), "pipeline": .array([.document(["$shardedDataDistribution": .document([:])])]),
                                                                               "cursor": .document([:])], database: "admin"), database: "admin", limit: nil) {
            for collection in distribution {
                for shard in collection["shards"]?.array?.compactMap(\.document) ?? [] {
                    guard let name = shard["shardName"]?.stringValue else { continue }
                    sizes[name, default: (0, 0)].bytes += shard["ownedSizeBytes"]?.number ?? 0
                    sizes[name, default: (0, 0)].documents += shard["numOwnedDocuments"]?.number ?? 0
                }
            }
        }
        if let map = try? await client.run(["getShardMap": .int32(1)], database: "admin"),
           let config = map["map"]?.document?["config"]?.stringValue {
            nodes.append(Self.hostsNode(id: "config", name: "Config servers", role: "config", connection: config, details: []))
        }
        do {
            let shards = try await client.run(["listShards": .int32(1)], database: "admin")["shards"]?.array?.compactMap(\.document) ?? []
            var children: [DatabaseOverview.Node] = []
            for shard in shards {
                let name = shard["_id"]?.stringValue ?? "?"
                var details: [String] = []
                if let size = sizes[name] { details += ["sharded data \(OverviewFormat.bytes(size.bytes))", "\(OverviewFormat.count(size.documents)) documents"] }
                if shard["draining"]?.boolValue == true { details.append("draining") }
                if let tags = shard["tags"]?.array, !tags.isEmpty { details.append("zones " + tags.compactMap(\.stringValue).joined(separator: ", ")) }
                var node = Self.hostsNode(id: "shard:" + name, name: name, role: "shard", connection: shard["host"]?.stringValue ?? "", details: details)
                if shard["draining"]?.boolValue == true { node.health = .warning }
                children.append(node)
            }
            nodes.append(DatabaseOverview.Node(id: "shards", name: "Shards", role: "shards", health: .unknown, details: ["\(children.count)"], children: children))
        } catch {
            overview.notes.append("listShards: \(error.localizedDescription)")
        }
        if let balancer = try? await client.run(["balancerStatus": .int32(1)], database: "admin") {
            let mode = balancer["mode"]?.stringValue ?? "?"
            let running = balancer["inBalancerRound"]?.boolValue == true
            overview.metrics.append(DatabaseOverview.Metric("balancer", "Balancer", mode, detail: running ? "balancing now" : "idle",
                                                            tone: mode == "off" ? .warning : .normal))
        }
        overview.nodes = nodes
    }

    /// "rs0/h1:27018,h2:27018": the set with its hosts under it.
    static func hostsNode(id: String, name: String, role: String, connection: String, details: [String]) -> DatabaseOverview.Node {
        let parts = connection.split(separator: "/", maxSplits: 1).map(String.init)
        let set = parts.count == 2 ? parts[0] : nil
        let hosts = (parts.last ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        let children = hosts.map { DatabaseOverview.Node(id: id + "/" + $0, name: $0, role: "member") }
        return DatabaseOverview.Node(id: id, name: name, role: set.map { role + " · " + $0 } ?? role, health: .unknown,
                                     details: details + ["\(hosts.count) hosts"], children: children)
    }

    /// What runs now, the longest first; idle cursors and this page's own currentOp left out.
    private func operations(_ client: MongoClient, sharded: Bool) async throws -> DatabaseOverview.Operations {
        var command: BSON.Document = ["currentOp": .int32(1), "active": .bool(true)]
        command["$all"] = .bool(false)
        let reply = try await client.run(command, database: "admin")
        let ops = (reply["inprog"]?.array ?? []).compactMap(\.document)
        return DatabaseOverview.Operations(columns: sharded ? ["Running", "Op", "Namespace", "Shard", "Plan", "Client", "Command"]
                                                            : ["Running", "Op", "Namespace", "Plan", "Client", "Command"],
                                           rows: Self.operationRows(ops, sharded: sharded))
    }

    /// What waits rather than works: drivers' awaitable hello (it sits for up to 10 s on purpose), the server's own
    /// threads, replication reading the oplog, change streams waiting for changes.
    static func isBackground(_ op: BSON.Document) -> Bool {
        let command = op["command"]?.document ?? [:]
        if let first = command.keys.first, ["hello", "isMaster", "ismaster"].contains(first), command["maxAwaitTimeMS"] != nil || command["topologyVersion"] != nil { return true }
        if let desc = op["desc"]?.stringValue, !desc.hasPrefix("conn") { return true }
        if op["ns"]?.stringValue == "local.oplog.rs" { return true }
        if command["getMore"] != nil, op["cursor"]?.document?["tailable"]?.boolValue == true || op["cursor"]?.document?["awaitData"]?.boolValue == true { return true }
        if op["originatingCommand"]?.document?["pipeline"]?.array?.first?.document?["$changeStream"] != nil { return true }
        return false
    }

    static func operationRows(_ ops: [BSON.Document], sharded: Bool) -> [DatabaseOverview.Operation] {
        ops.compactMap { op -> DatabaseOverview.Operation? in
            let command = op["command"]?.document ?? [:]
            if command["currentOp"] != nil { return nil }
            if command["pipeline"]?.array?.first?.document?["$currentOp"] != nil { return nil }
            if isBackground(op) { return nil }
            guard let id = op["opid"].map({ $0.stringValue ?? $0.int.map(String.init) ?? $0.shell(width: 0) }) else { return nil }
            let seconds = op["microsecs_running"]?.number.map { $0 / 1_000_000 } ?? op["secs_running"]?.number
            let text = BSON.document(command).shell(width: 0).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            var cells = [OverviewFormat.duration(seconds), op["op"]?.stringValue ?? "", op["ns"]?.stringValue ?? ""]
            if sharded { cells.append(op["shard"]?.stringValue ?? "") }
            cells += [op["planSummary"]?.stringValue ?? "", op["client"]?.stringValue ?? op["client_s"]?.stringValue ?? op["appName"]?.stringValue ?? "",
                      String(text.prefix(300))]
            return DatabaseOverview.Operation(id: id, seconds: seconds, cells: cells, text: text, stoppable: op["killPending"]?.boolValue != true)
        }
        .sorted { ($0.seconds ?? 0) > ($1.seconds ?? 0) }
    }
}
