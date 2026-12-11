import Foundation

// Redis's Overview: INFO's numbers, the cluster's nodes or the replication around this server, the clients doing
// something now and the slow log, read into the one DatabaseOverview every engine fills.

extension RedisSession {
    public func overview() async throws -> DatabaseOverview {
        typealias Metric = DatabaseOverview.Metric
        let info = try Self.checked(try await call(["INFO", "everything"])).string ?? ""
        let field = { (name: String) in Self.field(name, in: info) }
        let number = { (name: String) in field(name).flatMap(Double.init) }
        var overview = DatabaseOverview(title: "Redis \(field("redis_version") ?? "")" + (field("redis_mode").map { $0 == "standalone" ? "" : " · \($0)" } ?? ""))
        var notes: [String] = []

        if let clients = number("connected_clients") {
            let max = (try? await call(["CONFIG", "GET", "maxclients"]))?.elements?.last?.string.flatMap(Double.init)
            overview.metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(clients), detail: max.map { "of \(OverviewFormat.count($0))" },
                                           fill: max.map { clients / $0 }, amount: clients))
        }
        if let blocked = number("blocked_clients") {
            overview.metrics.append(Metric("conn.blocked", "Blocked clients", OverviewFormat.count(blocked), detail: "waiting in BLPOP and the like", amount: blocked))
        }
        if let used = number("used_memory") {
            let max = number("maxmemory").flatMap { $0 > 0 ? $0 : nil }
            let fill = max.map { used / $0 }
            overview.metrics.append(Metric("mem.used", "Memory", OverviewFormat.bytes(used),
                                           detail: max.map { "of \(OverviewFormat.bytes($0)), \(field("maxmemory_policy") ?? "")" } ?? "no maxmemory set",
                                           tone: (fill ?? 0) > 0.9 ? .bad : (fill ?? 0) > 0.75 ? .warning : .normal, fill: fill, amount: used))
        }
        if let rss = number("used_memory_rss") { overview.metrics.append(Metric("mem.rss", "Resident", OverviewFormat.bytes(rss), amount: rss)) }
        if let ratio = number("mem_fragmentation_ratio") {
            overview.metrics.append(Metric("fragmentation", "Fragmentation", String(format: "%.2f", ratio), detail: "resident ÷ used",
                                           tone: (ratio > 1.5 || ratio < 1) && (number("used_memory") ?? 0) > 100_000_000 ? .warning : .normal))
        }
        if let commands = number("total_commands_processed") {
            overview.metrics.append(Metric("op.commands", "Commands", OverviewFormat.count(commands), detail: "since start", counter: commands))
        }
        if let hits = number("keyspace_hits"), let misses = number("keyspace_misses") {
            if hits + misses > 0 {
                let ratio = hits / (hits + misses)
                overview.metrics.append(Metric("cachehit", "Key hits", OverviewFormat.percent(ratio), detail: "reads that found their key", fill: ratio))
            }
        }
        for (key, id, title) in [("expired_keys", "keys.expired", "Expired keys"), ("evicted_keys", "keys.evicted", "Evicted keys")] {
            if let value = number(key) {
                overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start",
                                               tone: key == "evicted_keys" && value > 0 ? .warning : .normal, counter: value))
            }
        }
        if let received = number("total_net_input_bytes") { overview.metrics.append(Metric("net.in", "Network in", OverviewFormat.bytes(received), detail: "since start", counter: received)) }
        if let sent = number("total_net_output_bytes") { overview.metrics.append(Metric("net.out", "Network out", OverviewFormat.bytes(sent), detail: "since start", counter: sent)) }
        let keys = Self.keyspace(info)
        if !keys.isEmpty {
            let total = keys.reduce(0) { $0 + $1.keys }
            overview.metrics.append(Metric("keys", "Keys", OverviewFormat.count(Double(total)),
                                           detail: keys.count == 1 ? keys[0].name : "in \(keys.count) databases"))
        }
        if let last = number("rdb_last_save_time") {
            let failed = field("rdb_last_bgsave_status").map { $0 != "ok" } ?? false
            overview.metrics.append(Metric("saved", "Last saved", OverviewFormat.duration(Date.now.timeIntervalSince1970 - last) + " ago",
                                           detail: field("aof_enabled") == "1" ? "AOF on" : "snapshots only", tone: failed ? .bad : .normal))
        }
        if let uptime = number("uptime_in_seconds") { overview.metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime))) }

        // The cluster's nodes, or this server's replicas or the master it follows.
        if field("cluster_enabled") == "1", let text = (try? await call(["CLUSTER", "NODES"]))?.string {
            overview.nodes = Self.clusterNodes(text)
        } else if field("role") == "slave" {
            let link = field("master_link_status")
            let lag = number("master_last_io_seconds_ago")
            overview.nodes = [DatabaseOverview.Node(id: "master", name: "\(field("master_host") ?? "?"):\(field("master_port") ?? "?")", role: "master",
                                                    health: link == "up" ? .good : .bad, details: ["link \(link ?? "?")"],
                                                    children: [DatabaseOverview.Node(id: "self", name: String(localized: "this server"), role: "replica",
                                                                                     health: link == "up" ? ((lag ?? 0) > 10 ? .warning : .good) : .bad,
                                                                                     details: lag.map { ["heard \(OverviewFormat.duration($0)) ago"] } ?? [])])]
        } else if let count = number("connected_slaves"), count > 0 {
            let offset = number("master_repl_offset") ?? 0
            let replicas = (0..<Int(count)).compactMap { index -> DatabaseOverview.Node? in
                guard let line = field("slave\(index)") else { return nil }
                let parts = Self.commaFields(line)
                let behind = parts["offset"].flatMap(Double.init).map { offset - $0 }
                return DatabaseOverview.Node(id: "slave\(index)", name: "\(parts["ip"] ?? "?"):\(parts["port"] ?? "?")", role: "replica",
                                             health: parts["state"] == "online" ? ((behind ?? 0) > 1_000_000 ? .warning : .good) : .warning,
                                             details: [parts["state"], behind.map { "\(OverviewFormat.bytes($0)) behind" }].compactMap { $0 })
            }
            overview.nodes = [DatabaseOverview.Node(id: "master", name: String(localized: "this server"), role: "master", health: .good,
                                                    details: [DatabaseOverview.count(replicas.count, "replica")], children: replicas)]
        }

        // Clients in the middle of a command; idle ones and this connection are left out.
        do {
            let list = try await call(["CLIENT", "LIST"]).string ?? ""
            let me = try await call(["CLIENT", "ID"]).integer.map(String.init)
            let busy = Self.clients(list).filter { client in
                client["id"] != me && !["NULL", "", nil].contains(client["cmd"]) && client["flags"].map { !$0.contains("S") && !$0.contains("M") } ?? true
                    && (client["cmd"].map { !["ping", "client|list", "info", "replconf"].contains($0) } ?? true)
            }
            let total = Self.clients(list).count
            overview.operations = DatabaseOverview.Operations(
                columns: ["Connected", "Idle", "Command", "Name", "Client", "Database", "Memory"],
                rows: busy.map { client in
                    let idle = client["idle"].flatMap(Double.init) ?? 0
                    return DatabaseOverview.Operation(id: client["id"] ?? "", seconds: nil,
                                                      cells: [OverviewFormat.duration(client["age"].flatMap(Double.init)), OverviewFormat.duration(idle), client["cmd"] ?? "",
                                                              client["name"] ?? "", client["addr"] ?? "", client["db"] ?? "",
                                                              OverviewFormat.bytes(client["tot-mem"].flatMap(Double.init))],
                                                      text: client.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))
                })
            overview.operations?.longSeconds = .infinity
            if busy.isEmpty, total > 0 { notes.append(String(localized: "Clients connected: \(total), none in a command now.")) }
        } catch {
            notes.append("CLIENT LIST: \(error.localizedDescription)")
        }

        if !keys.isEmpty {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Databases"), columns: ["Database", "Keys", "With expiry", "Average TTL"],
                                                          rows: keys.map { [$0.name, OverviewFormat.count(Double($0.keys)), OverviewFormat.count(Double($0.expires)),
                                                                            $0.averageTTL > 0 ? OverviewFormat.duration(Double($0.averageTTL) / 1000) : ""] }))
        }
        // A sentinel keeps no slow log; its masters are on its Sentinel page.
        if field("redis_mode") != "sentinel" {
            do {
                let entries = try await call(["SLOWLOG", "GET", "30"]).elements ?? []
                let rows = entries.compactMap { entry -> [String]? in
                    guard let parts = entry.elements, parts.count >= 4 else { return nil }
                    let started = parts[1].integer.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                    let micros = Double(parts[2].integer ?? 0)
                    let command = (parts[3].elements ?? []).compactMap(\.string).joined(separator: " ")
                    return [started.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "", String(format: "%.1f", micros / 1000), String(command.prefix(300)),
                            parts.count > 4 ? parts[4].string ?? "" : ""]
                }
                if !rows.isEmpty {
                    overview.tables.append(DatabaseOverview.Table(title: String(localized: "Slow log"), columns: ["When", "Took, ms", "Command", "Client"], rows: rows))
                }
            } catch {
                notes.append("SLOWLOG: \(error.localizedDescription)")
            }
        }
        overview.notes = notes
        return overview
    }

    /// Disconnects a client found by `overview`.
    public func killClient(_ id: String) async throws {
        guard id.allSatisfy(\.isNumber) else { throw RedisError(message: "Not a client's id: \(id)") }
        try await call(["CLIENT", "KILL", "ID", id])
    }

    struct Keyspace: Equatable {
        let name: String
        let keys: Int
        let expires: Int
        let averageTTL: Int
    }

    /// INFO's "db0:keys=1,expires=0,avg_ttl=0" lines.
    static func keyspace(_ info: String) -> [Keyspace] {
        info.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("db"), let colon = line.firstIndex(of: ":"), line[line.index(line.startIndex, offsetBy: 2)..<colon].allSatisfy(\.isNumber) else { return nil }
            let fields = commaFields(String(line[line.index(after: colon)...]))
            guard let keys = fields["keys"].flatMap(Int.init) else { return nil }
            return Keyspace(name: String(line[..<colon]), keys: keys, expires: fields["expires"].flatMap(Int.init) ?? 0, averageTTL: fields["avg_ttl"].flatMap(Int.init) ?? 0)
        }
    }

    static func commaFields(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        for part in text.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        return fields
    }

    /// CLIENT LIST's lines of "id=3 addr=… cmd=…".
    static func clients(_ text: String) -> [[String: String]] {
        text.split(whereSeparator: \.isNewline).map { line in
            var fields: [String: String] = [:]
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
            }
            return fields
        }
    }

    /// CLUSTER NODES: each master with its slots and the replicas following it.
    static func clusterNodes(_ text: String) -> [DatabaseOverview.Node] {
        struct Line { let id, address, flags, master, link: String; let slots: [String] }
        let lines = text.split(whereSeparator: \.isNewline).compactMap { line -> Line? in
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 8 else { return nil }
            return Line(id: parts[0], address: parts[1].split(separator: "@").first.map(String.init) ?? parts[1], flags: parts[2], master: parts[3],
                        link: parts[7], slots: Array(parts.dropFirst(8)))
        }
        func health(_ line: Line) -> DatabaseOverview.Node.Health {
            line.flags.contains("fail?") ? .warning : line.flags.contains("fail") ? .bad : line.link == "connected" ? .good : .warning
        }
        func details(_ line: Line) -> [String] {
            [line.flags.contains("myself") ? "this server" : nil, line.link == "connected" ? nil : line.link,
             line.flags.contains("fail") ? line.flags.split(separator: ",").filter { $0.contains("fail") }.joined(separator: ", ") : nil].compactMap { $0 }
        }
        let masters = lines.filter { $0.flags.contains("master") }.sorted { ($0.slots.first ?? "") < ($1.slots.first ?? "") }
        return masters.map { master in
            let replicas = lines.filter { $0.master == master.id }.map { replica in
                DatabaseOverview.Node(id: replica.id, name: replica.address, role: "replica", health: health(replica), details: details(replica))
            }
            let slots = master.slots.filter { !$0.hasPrefix("[") }
            return DatabaseOverview.Node(id: master.id, name: master.address, role: "master", health: health(master),
                                         details: [slots.isEmpty ? "no slots" : "slots \(slots.joined(separator: ", "))"] + details(master), children: replicas)
        }
    }
}
