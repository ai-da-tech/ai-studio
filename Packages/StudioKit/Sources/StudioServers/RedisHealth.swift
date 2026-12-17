import Databases
import Foundation

/// What redis_status, redis_slowlog and redis_errors read: INFO, SLOWLOG GET, LATENCY LATEST and CONFIG GET of
/// this node — in a cluster, of the node connected to. Every command only reads; one renamed or refused by the
/// provider becomes a note.
struct RedisHealth: Sendable {
    let cluster: Bool
    let run: @Sendable ([String]) async throws -> RedisReply

    func reply(_ command: [String], _ notes: inout [String]) async -> RedisReply? {
        do {
            return try await run(command)
        } catch {
            notes.append("\(command.joined(separator: " ")) wasn't run: \(HealthShape.cut(error.localizedDescription, 240) ?? "").")
            return nil
        }
    }

    func info(_ section: String?, _ notes: inout [String]) async -> [String: String] {
        guard let text = await reply(section.map { ["INFO", $0] } ?? ["INFO"], &notes)?.string else { return [:] }
        return Self.fields(text)
    }

    /// INFO's "name:value" lines.
    static func fields(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        return fields
    }

    /// "ip=10.0.0.2,port=6379,state=online,offset=123,lag=0" as its pairs.
    static func pairs(_ text: String) -> [String: String] {
        var pairs: [String: String] = [:]
        for part in text.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { pairs[pair[0]] = pair[1] }
        }
        return pairs
    }

    func config(_ name: String) async -> String? {
        guard let reply = try? await run(["CONFIG", "GET", name]) else { return nil }
        if case .map(let pairs) = reply { return pairs.first?.value.string }
        let items = reply.elements ?? []
        return items.count >= 2 ? items[1].string : nil
    }

    // MARK: Status

    func status() async -> [String: Any] {
        var notes: [String] = []
        let info = await info(nil, &notes)
        var answer = Self.status(info)
        if info["maxclients"] == nil, let maxClients = await config("maxclients"), var clients = answer["clients"] as? [String: Any] {
            clients["max"] = HealthShape.round(maxClients)
            clients["used_percent"] = HealthShape.percent(HealthShape.number(info["connected_clients"]), of: HealthShape.number(maxClients))
            answer["clients"] = clients
        }
        if cluster, let text = await reply(["CLUSTER", "INFO"], &notes)?.string {
            let state = Self.fields(text)
            answer["cluster"] = HealthShape.object(["state": state["cluster_state"], "slots_ok": HealthShape.round(state["cluster_slots_ok"]),
                                                    "slots_failing": HealthShape.round(state["cluster_slots_fail"]), "slots_possibly_failing": HealthShape.round(state["cluster_slots_pfail"]),
                                                    "known_nodes": HealthShape.round(state["cluster_known_nodes"]), "masters": HealthShape.round(state["cluster_size"])])
            notes.append("INFO is this node's: each node of the cluster has its own.")
        }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    static func status(_ info: [String: String]) -> [String: Any] {
        let hits = HealthShape.number(info["keyspace_hits"]), misses = HealthShape.number(info["keyspace_misses"])
        let maxMemory = HealthShape.number(info["maxmemory"]).flatMap { $0 > 0 ? $0 : nil }
        var replication: [String: Any] = ["role": info["role"] ?? "?"]
        if info["role"] == "master" {
            let offset = HealthShape.number(info["master_repl_offset"])
            let replicas = info.keys.filter { $0.range(of: #"^slave\d+$"#, options: .regularExpression) != nil }.sorted().map { key in
                let replica = pairs(info[key] ?? "")
                return HealthShape.object(["address": [replica["ip"], replica["port"]].compactMap { $0 }.joined(separator: ":"), "state": replica["state"],
                                           "lag_s": HealthShape.round(replica["lag"]),
                                           "behind_bytes": offset.flatMap { offset in HealthShape.number(replica["offset"]).map { HealthShape.round(max(0, offset - $0)) } } ?? nil])
            }
            replication["replicas"] = replicas
        } else if info["role"] == "slave" {
            replication.merge(HealthShape.object([
                "master": [info["master_host"], info["master_port"]].compactMap { $0 }.joined(separator: ":"),
                "link": info["master_link_status"], "last_io_s_ago": HealthShape.round(info["master_last_io_seconds_ago"]),
                "link_down_s": HealthShape.round(info["master_link_down_since_seconds"]), "syncing": info["master_sync_in_progress"] == "1" ? true : nil,
            ])) { $1 }
        }
        var keyspace: [String: Any] = [:]
        for (key, value) in info where key.hasPrefix("db") && Int(key.dropFirst(2)) != nil {
            let database = pairs(value)
            keyspace[key] = HealthShape.object(["keys": HealthShape.round(database["keys"]), "expiring": HealthShape.round(database["expires"])])
        }
        let maxClients = HealthShape.number(info["maxclients"])
        return HealthShape.object([
            "version": info["redis_version"] ?? info["valkey_version"],
            "mode": info["redis_mode"] ?? info["server_mode"],
            "uptime_s": HealthShape.round(info["uptime_in_seconds"]),
            "replication": replication,
            "clients": HealthShape.object(["connected": HealthShape.round(info["connected_clients"]), "blocked": HealthShape.round(info["blocked_clients"]),
                                           "max": HealthShape.round(maxClients), "used_percent": HealthShape.percent(HealthShape.number(info["connected_clients"]), of: maxClients),
                                           "rejected_since_start": HealthShape.round(info["rejected_connections"])]),
            "memory": HealthShape.object([
                "used_bytes": HealthShape.round(info["used_memory"]), "peak_bytes": HealthShape.round(info["used_memory_peak"]),
                "rss_bytes": HealthShape.round(info["used_memory_rss"]), "max_bytes": HealthShape.round(maxMemory),
                "used_percent": HealthShape.percent(HealthShape.number(info["used_memory"]), of: maxMemory), "policy": info["maxmemory_policy"],
                "fragmentation_ratio": HealthShape.round(info["mem_fragmentation_ratio"]),
            ]),
            "keys": keyspace.isEmpty ? nil : keyspace,
            "hit_percent": HealthShape.percent(hits, of: (hits ?? 0) + (misses ?? 0)),
            "evicted_since_start": HealthShape.round(info["evicted_keys"]),
            "expired_since_start": HealthShape.round(info["expired_keys"]),
            "ops_per_s": HealthShape.round(info["instantaneous_ops_per_sec"]),
            "commands_since_start": HealthShape.round(info["total_commands_processed"]),
            "persistence": HealthShape.object([
                "loading": info["loading"] == "1" ? true : nil,
                "rdb_last_save": HealthShape.time(info["rdb_last_save_time"]), "rdb_last_status": info["rdb_last_bgsave_status"],
                "rdb_changes_since_save": HealthShape.round(info["rdb_changes_since_last_save"]), "rdb_saving": info["rdb_bgsave_in_progress"] == "1" ? true : nil,
                "aof": info["aof_enabled"].map { $0 == "1" ? "on" : "off" },
                "aof_last_write_status": info["aof_enabled"] == "1" ? info["aof_last_write_status"] : nil,
                "aof_last_rewrite_status": info["aof_enabled"] == "1" ? info["aof_last_bgrewrite_status"] : nil,
            ]),
        ])
    }

    // MARK: Slow log

    struct SlowEntry: Equatable {
        var id: Int64
        var at: Date
        var microseconds: Int64
        var arguments: [String]
        var client: String?
        var name: String?
    }

    static func slowEntries(_ reply: RedisReply) -> [SlowEntry] {
        (reply.elements ?? []).compactMap { entry in
            let fields = entry.elements ?? []
            guard fields.count >= 4, let id = fields[0].integer, let at = fields[1].integer, let duration = fields[2].integer else { return nil }
            return SlowEntry(id: id, at: Date(timeIntervalSince1970: TimeInterval(at)), microseconds: duration,
                             arguments: (fields[3].elements ?? []).compactMap(\.string),
                             client: fields.count > 4 ? fields[4].string.flatMap { $0.isEmpty ? nil : $0 } : nil,
                             name: fields.count > 5 ? fields[5].string.flatMap { $0.isEmpty ? nil : $0 } : nil)
        }
    }

    /// A command as redis-cli shows it, its long arguments cut.
    static func line(_ arguments: [String]) -> String {
        HealthShape.cut(arguments.map { $0.count > 80 ? String($0.prefix(80)) + "…" : $0 }.joined(separator: " ")) ?? ""
    }

    func slowlog(_ period: ToolPeriod, minMS: Double, limit: Int) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = ["period": period.json, "min_ms": HealthShape.round(minMS) ?? 0]
        let threshold = await config("slowlog-log-slower-than"), length = await config("slowlog-max-len")
        guard let reply = await reply(["SLOWLOG", "GET", "1000"], &notes) else {
            answer["notes"] = notes
            return answer
        }
        let all = Self.slowEntries(reply)
        Self.slowlogCoverage(all, period, length: length.flatMap { Int($0) }, &notes)
        let entries = all.filter { period.contains($0.at) && Double($0.microseconds) / 1000 >= minMS }
        answer["source"] = "SLOWLOG of this node" + (threshold.map { ", commands slower than \(HealthShape.round(Double($0) ?? 0).map { "\($0)" } ?? $0) µs" } ?? "")
            + (length.map { ", its last \($0) kept" } ?? "")
        answer.merge(Self.slowlogShape(entries, limit: limit, &notes)) { $1 }
        if threshold == "-1" { notes.append("The slow log is off: CONFIG SET slowlog-log-slower-than 10000 keeps commands slower than 10 ms.") }
        if cluster { notes.append("This node's slow log only: each node of the cluster keeps its own.") }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    static func slowlogCoverage(_ all: [SlowEntry], _ period: ToolPeriod, length: Int?, _ notes: inout [String]) {
        if let length, all.count >= length, let oldest = all.map(\.at).min(), oldest > period.start {
            notes.append("The slow log keeps only its last \(length) entries, which begin at \(ToolPeriod.iso(oldest)); raise slowlog-max-len to keep more.")
        }
    }

    /// The slowest entries, and the commands they were by name with how many, total and longest.
    static func slowlogShape(_ entries: [SlowEntry], limit: Int, _ notes: inout [String]) -> [String: Any] {
        var byCommand: [String: (count: Int, total: Double, max: Double)] = [:]
        for entry in entries {
            let name = (entry.arguments.first ?? "?").uppercased()
            let ms = Double(entry.microseconds) / 1000
            let old = byCommand[name] ?? (0, 0, 0)
            byCommand[name] = (old.count + 1, old.total + ms, max(old.max, ms))
        }
        let slowest = entries.sorted { $0.microseconds > $1.microseconds }
        return [
            "count": entries.count,
            "by_command": byCommand.sorted { $0.value.total > $1.value.total }.map { name, tally in
                HealthShape.object(["command": name, "calls": tally.count, "total_ms": HealthShape.round(tally.total), "max_ms": HealthShape.round(tally.max)])
            },
            "slowest": capped(slowest, limit, &notes).map { entry in
                HealthShape.object(["at": ToolPeriod.iso(entry.at), "ms": HealthShape.round(Double(entry.microseconds) / 1000), "command": line(entry.arguments),
                                    "client": entry.client, "client_name": entry.name])
            },
        ]
    }

    private static func capped(_ entries: [SlowEntry], _ limit: Int, _ notes: inout [String]) -> [SlowEntry] {
        HealthShape.capped(entries, limit, "slow commands", &notes)
    }

    // MARK: Errors

    func errors(_ period: ToolPeriod) async -> [String: Any] {
        var notes: [String] = []
        let errorstats = await info("errorstats", &notes)
        let stats = await info("stats", &notes)
        let persistence = await info("persistence", &notes)
        let commands = await info("commandstats", &notes)
        var answer = Self.errors(errorstats: errorstats, stats: stats, persistence: persistence, commands: commands)
        answer["period"] = period.json
        if let latest = await reply(["LATENCY", "LATEST"], &notes) {
            let events = Self.latency(latest, period)
            answer["latency"] = events.isEmpty ? "No latency events: latency-monitor-threshold is 0 (off) or nothing passed it. CONFIG SET latency-monitor-threshold 100 records events over 100 ms."
                as Any : events
        }
        if cluster { notes.append("This node's counters only: each node of the cluster keeps its own.") }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    static func errors(errorstats: [String: String], stats: [String: String], persistence: [String: String], commands: [String: String]) -> [String: Any] {
        var replies: [String: Any] = [:]
        for (key, value) in errorstats where key.hasPrefix("errorstat_") {
            if let count = HealthShape.round(pairs(value)["count"]) { replies[String(key.dropFirst("errorstat_".count))] = count }
        }
        let failing = commands.compactMap { key, value -> (name: String, calls: String?, failed: Double, rejected: Double)? in
            guard key.hasPrefix("cmdstat_") else { return nil }
            let stat = pairs(value)
            let failed = HealthShape.number(stat["failed_calls"]) ?? 0, rejected = HealthShape.number(stat["rejected_calls"]) ?? 0
            return failed + rejected > 0 ? (String(key.dropFirst("cmdstat_".count)), stat["calls"], failed, rejected) : nil
        }
        .sorted { $0.failed + $0.rejected > $1.failed + $1.rejected }
        .prefix(20).map { command in
            HealthShape.object(["command": command.name, "calls": HealthShape.round(command.calls),
                                "failed": command.failed > 0 ? HealthShape.round(command.failed) : nil, "rejected": command.rejected > 0 ? HealthShape.round(command.rejected) : nil])
        }
        var problems: [String] = []
        if let status = persistence["rdb_last_bgsave_status"], status != "ok" { problems.append("The last RDB save failed (rdb_last_bgsave_status \(status)).") }
        if persistence["aof_enabled"] == "1" {
            if let status = persistence["aof_last_write_status"], status != "ok" { problems.append("The last AOF write failed (aof_last_write_status \(status)).") }
            if let status = persistence["aof_last_bgrewrite_status"], status != "ok" { problems.append("The last AOF rewrite failed (aof_last_bgrewrite_status \(status)).") }
        }
        return HealthShape.object([
            "about": "Redis counts errors since its start (or CONFIG RESETSTAT), without times; only latency events carry theirs.",
            "error_replies": replies.isEmpty ? nil : replies,
            "error_replies_total": HealthShape.round(stats["total_error_replies"]),
            "unexpected_error_replies": HealthShape.round(stats["unexpected_error_replies"]),
            "failing_commands": failing.isEmpty ? nil : Array(failing),
            "rejected_connections": HealthShape.round(stats["rejected_connections"]),
            "evicted_keys": HealthShape.round(stats["evicted_keys"]),
            "persistence": problems.isEmpty ? "ok" as Any : problems,
        ])
    }

    /// LATENCY LATEST's events: name, when last, the latest and the longest, whether the last was in the period.
    static func latency(_ reply: RedisReply, _ period: ToolPeriod) -> [[String: Any]] {
        (reply.elements ?? []).compactMap { event in
            let fields = event.elements ?? []
            guard fields.count >= 4, let name = fields[0].string, let at = fields[1].integer else { return nil }
            let time = Date(timeIntervalSince1970: TimeInterval(at))
            return HealthShape.object(["event": name, "last": ToolPeriod.iso(time), "in_period": period.contains(time),
                                       "latest_ms": HealthShape.round(fields[2].integer.map(Double.init)), "max_ms": HealthShape.round(fields[3].integer.map(Double.init))])
        }
    }
}
