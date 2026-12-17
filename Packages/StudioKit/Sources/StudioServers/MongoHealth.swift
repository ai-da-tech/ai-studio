import Databases
import Foundation

/// What mongodb_status, mongodb_slow_queries and mongodb_errors read: serverStatus, the replica set's or the sharded
/// cluster's state, currentOp, the server's log as getLog keeps it in memory (its last 1024 lines, JSON from MongoDB
/// 4.4) and a database's system.profile. Every command only reads; one the user may not run becomes a note.
struct MongoHealth: Sendable {
    /// sharded, replicaSet or standalone.
    let topology: String
    /// A command and the database it is sent to; its reply.
    let run: @Sendable (BSON.Document, String) async throws -> BSON.Document

    static let rights = "It needs the clusterMonitor role"

    func command(_ command: BSON.Document, _ notes: inout [String], database: String = "admin") async -> BSON.Document? {
        do {
            return try await run(command, database)
        } catch {
            notes.append("\(command.keys.first ?? "The command") wasn't run: \(HealthShape.cut(error.localizedDescription, 240) ?? ""). \(Self.rights).")
            return nil
        }
    }

    // MARK: Status

    func status(minSeconds: Double) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = ["topology": topology]
        if let status = await command(["serverStatus": .int32(1), "repl": .int32(1), "metrics": .int32(0), "locks": .int32(0)], &notes) {
            answer.merge(Self.serverStatus(status)) { $1 }
        }
        switch topology {
        case "replicaSet":
            if let set = await command(["replSetGetStatus": .int32(1)], &notes) { answer["replica_set"] = Self.replicaSet(set) }
        case "sharded":
            var sharding: [String: Any] = [:]
            if let shards = await command(["listShards": .int32(1)], &notes) {
                sharding["shards"] = (shards["shards"]?.array ?? []).compactMap(\.document).map { shard in
                    HealthShape.object(["id": shard["_id"]?.stringValue, "host": shard["host"]?.stringValue, "draining": shard["draining"]?.boolValue == true ? true : nil,
                                        "state": shard["state"]?.number.map { $0 == 1 ? "active" : "\(Int($0))" }])
                }
            }
            if let balancer = await command(["balancerStatus": .int32(1)], &notes) {
                sharding["balancer"] = HealthShape.object(["mode": balancer["mode"]?.stringValue, "balancing_now": balancer["inBalancerRound"]?.boolValue,
                                                           "rounds": HealthShape.round(balancer["numBalancerRounds"]?.number)])
            }
            answer["sharding"] = sharding
        default:
            break
        }
        let running = await running(minSeconds * 1000, &notes)
        if !running.isEmpty { answer["running"] = running }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    static func serverStatus(_ status: BSON.Document) -> [String: Any] {
        let connections = status["connections"]?.document ?? [:]
        let current = connections["current"]?.number, available = connections["available"]?.number
        let cache = status["wiredTiger"]?.document?["cache"]?.document
        let used = cache?["bytes currently in the cache"]?.number, limit = cache?["maximum bytes configured"]?.number
        let memory = status["mem"]?.document
        let queue = status["globalLock"]?.document?["currentQueue"]?.document
        let repl = status["repl"]?.document
        func numbers(_ document: BSON.Document?) -> [String: Any] {
            var numbers: [String: Any] = [:]
            for (key, value) in document?.fields ?? [] { if let number = HealthShape.round(value.number) { numbers[key] = number } }
            return numbers
        }
        return HealthShape.object([
            "version": status["version"]?.stringValue,
            "process": status["process"]?.stringValue,
            "host": status["host"]?.stringValue,
            "uptime_s": HealthShape.round(status["uptime"]?.number),
            "connections": HealthShape.object(["current": HealthShape.round(current), "available": HealthShape.round(available),
                                               "used_percent": HealthShape.percent(current, of: (current ?? 0) + (available ?? 0)),
                                               "active": HealthShape.round(connections["active"]?.number), "created": HealthShape.round(connections["totalCreated"]?.number)]),
            "opcounters_since_start": status["opcounters"].map { numbers($0.document) },
            "memory_mb": memory.map { HealthShape.object(["resident": HealthShape.round($0["resident"]?.number), "virtual": HealthShape.round($0["virtual"]?.number)]) },
            "cache": cache.map { cache in
                HealthShape.object(["used_bytes": HealthShape.round(used), "max_bytes": HealthShape.round(limit), "used_percent": HealthShape.percent(used, of: limit),
                                    "dirty_bytes": HealthShape.round(cache["tracked dirty bytes in the cache"]?.number)])
            },
            "waiting_for_locks": queue.map { HealthShape.object(["readers": HealthShape.round($0["readers"]?.number), "writers": HealthShape.round($0["writers"]?.number)]) },
            "asserts_since_start": status["asserts"].map { numbers($0.document) },
            "replication": repl.map { repl in
                HealthShape.object(["set": repl["setName"]?.stringValue, "primary": repl["primary"]?.stringValue,
                                    "writable_primary": (repl["isWritablePrimary"] ?? repl["ismaster"])?.boolValue, "secondary": repl["secondary"]?.boolValue])
            },
        ])
    }

    /// The members with their state, health and how far each is behind the primary.
    static func replicaSet(_ status: BSON.Document) -> [String: Any] {
        let members = (status["members"]?.array ?? []).compactMap(\.document)
        func optime(_ member: BSON.Document) -> Double? {
            if case .date(let ms)? = member["optimeDate"] { return Double(ms) / 1000 }
            return nil
        }
        let primary = members.first { $0["stateStr"]?.stringValue == "PRIMARY" }.flatMap(optime)
        return HealthShape.object([
            "set": status["set"]?.stringValue,
            "members": members.map { member in
                let state = member["stateStr"]?.stringValue
                return HealthShape.object([
                    "host": member["name"]?.stringValue, "state": state, "healthy": member["health"]?.number == 1,
                    "lag_s": state == "SECONDARY" ? primary.flatMap { primary in optime(member).map { HealthShape.round(max(0, primary - $0)) } } ?? nil : nil,
                    "ping_ms": HealthShape.round(member["pingMs"]?.number), "uptime_s": HealthShape.round(member["uptime"]?.number),
                    "syncs_from": member["syncSourceHost"]?.stringValue, "message": member["lastHeartbeatMessage"]?.stringValue,
                    "this_server": member["self"]?.boolValue == true ? true : nil,
                ])
            },
        ])
    }

    /// Operations running at least `ms`, the longest first; the server's own waits left out.
    func running(_ ms: Double, _ notes: inout [String]) async -> [[String: Any]] {
        guard let reply = await command(["currentOp": .int32(1), "active": .bool(true), "microsecs_running": .document(["$gte": .int64(Int64(ms * 1000))])], &notes)
        else { return [] }
        let ops = (reply["inprog"]?.array ?? []).compactMap(\.document).filter { !Self.isBackground($0) }
        return ops.sorted { ($0["microsecs_running"]?.number ?? 0) > ($1["microsecs_running"]?.number ?? 0) }.prefix(20).map { op in
            HealthShape.object([
                "opid": op["opid"].map { $0.stringValue ?? $0.int.map(String.init) ?? "" },
                "running_s": HealthShape.round(op["microsecs_running"].flatMap(\.number).map { $0 / 1_000_000 } ?? op["secs_running"]?.number),
                "op": op["op"]?.stringValue, "namespace": op["ns"]?.stringValue, "shard": op["shard"]?.stringValue, "plan": op["planSummary"]?.stringValue,
                "client": op["client"]?.stringValue ?? op["client_s"]?.stringValue, "app": op["appName"]?.stringValue,
                "waiting_for_lock": op["waitingForLock"]?.boolValue == true ? true : nil,
                "command": HealthShape.cut(op["command"]?.document.map { Self.trimmed($0).shell(width: 0) }),
            ])
        }
    }

    static func isBackground(_ op: BSON.Document) -> Bool {
        let command = op["command"]?.document ?? [:]
        if command["currentOp"] != nil || command["pipeline"]?.array?.first?.document?["$currentOp"] != nil { return true }
        // On mongos, currentOp itself goes to each shard as an aggregate over admin and comes back by getMore.
        if command["getMore"] != nil, command["collection"]?.stringValue == "$cmd.aggregate" { return true }
        if op["originatingCommand"]?.document?["pipeline"]?.array?.first?.document?["$currentOp"] != nil { return true }
        if let first = command.keys.first, ["hello", "isMaster", "ismaster"].contains(first) { return true }
        if let desc = op["desc"]?.stringValue, !desc.hasPrefix("conn") { return true }
        if op["ns"]?.stringValue == "local.oplog.rs" { return true }
        if op["cursor"]?.document?["tailable"]?.boolValue == true { return true }
        return op["originatingCommand"]?.document?["pipeline"]?.array?.first?.document?["$changeStream"] != nil
    }

    /// A command without what drivers add to every one.
    static func trimmed(_ command: BSON.Document) -> BSON.Document {
        BSON.Document(command.fields.filter { !["lsid", "$clusterTime", "$db", "$readPreference", "txnNumber", "autocommit", "$audit", "$client", "mayBypassWriteBlocking"].contains($0.key) })
    }

    // MARK: The log

    struct LogLine {
        var time: Date
        var severity: String
        var component: String
        var id: Int?
        var message: String
        var attributes: [String: Any]
        /// The command's name, as the line spells it first.
        var commandName: String?
    }

    /// The server's log lines in memory, and where they begin.
    func log(_ notes: inout [String]) async -> [LogLine]? {
        guard let reply = await command(["getLog": .string("global")], &notes) else { return nil }
        let lines = (reply["log"]?.array ?? []).compactMap(\.stringValue)
        let parsed = lines.compactMap(Self.logLine)
        if parsed.count < lines.count {
            notes.append("\(lines.count - parsed.count) log lines weren't JSON (MongoDB before 4.4) and were skipped.")
        }
        return parsed
    }

    static func logLine(_ text: String) -> LogLine? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let stamp = (object["t"] as? [String: Any])?["$date"] as? String, let time = time(stamp) else { return nil }
        let name = text.firstMatch(of: /"command":\{"([^"]+)"/).map { String($0.output.1) }
        return LogLine(time: time, severity: object["s"] as? String ?? "", component: object["c"] as? String ?? "", id: object["id"] as? Int,
                       message: object["msg"] as? String ?? "", attributes: object["attr"] as? [String: Any] ?? [:], commandName: name)
    }

    /// "2026-12-17T09:00:00.123+03:00" or "…Z".
    static func time(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Whether the log in memory reaches back to the period's start; a note when it doesn't.
    static func coverage(_ lines: [LogLine], _ period: ToolPeriod, _ notes: inout [String]) {
        guard let first = lines.map(\.time).min() else { return }
        if first > period.start {
            notes.append("The server keeps only its last 1024 log lines in memory, which begin at \(ToolPeriod.iso(first)); what came before is in its log file.")
        }
    }

    static func json(_ value: Any?, _ length: Int = 300) -> String? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return HealthShape.cut(String(decoding: data, as: UTF8.self), length)
    }

    // MARK: Slow operations

    struct Slow {
        var key: String
        var namespace: String
        var command: String
        var plan: String?
        var at: Date
        var ms: Double
        var docsExamined: Double?
        var keysExamined: Double?
        var returned: Double?
        var example: String?
    }

    func slowQueries(_ period: ToolPeriod, _ options: HealthShape.Options, database: String?) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = ["period": period.json, "min_ms": HealthShape.round(options.minMS) ?? 0]
        if let lines = await log(&notes) {
            Self.coverage(lines, period, &notes)
            let slow = Self.slowFromLog(lines, period, minMS: options.minMS)
            answer["log"] = HealthShape.object([
                "source": "getLog global: \"Slow query\" lines" + (topology == "sharded" ? " of this router (mongos); each shard's own log has its side" : ""),
                "operations": HealthShape.capped(Self.grouped(slow, order: options.order), options.limit, "kinds of operations", &notes),
            ])
        }
        if let database, !database.isEmpty {
            let level = await command(["profile": .int32(-1)], &notes, database: database)
            let was = level?["was"]?.number ?? 0
            if was == 0 {
                notes.append("Profiling is off in \(database), so its system.profile has nothing new: db.setProfilingLevel(1, { slowms: \(Int(options.minMS)) }) keeps slow operations there.")
            }
            let filter: BSON.Document = ["ts": .document(["$gte": .date(Int64(period.start.timeIntervalSince1970 * 1000)), "$lte": .date(Int64(period.end.timeIntervalSince1970 * 1000))]),
                                         "millis": .document(["$gte": .double(options.minMS)])]
            if let reply = await command(["find": .string("system.profile"), "filter": .document(filter), "sort": .document(["millis": .int32(-1)]),
                                          "limit": .int32(500), "singleBatch": .bool(true)], &notes, database: database) {
                let profiled = (reply["cursor"]?.document?["firstBatch"]?.array ?? []).compactMap(\.document).compactMap(Self.slowFromProfile)
                answer["profile"] = HealthShape.object([
                    "source": "\(database).system.profile (level \(Int(was)), slowms \(level?["slowms"]?.int.map(String.init) ?? "?"))",
                    "operations": HealthShape.capped(Self.grouped(profiled, order: options.order), options.limit, "kinds of operations", &notes),
                ])
            }
        } else {
            notes.append("Give database to read its system.profile too, where profiling is on.")
        }
        let running = await running(options.minMS, &notes)
        if !running.isEmpty { answer["running_now"] = running }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    static func slowFromLog(_ lines: [LogLine], _ period: ToolPeriod, minMS: Double) -> [Slow] {
        lines.compactMap { line in
            guard line.message == "Slow query", period.contains(line.time) else { return nil }
            let attributes = line.attributes
            guard let ms = (attributes["durationMillis"] as? NSNumber)?.doubleValue, ms >= minMS else { return nil }
            let command = attributes["command"] as? [String: Any] ?? [:]
            let name = line.commandName ?? (attributes["type"] as? String) ?? "?"
            let namespace = attributes["ns"] as? String ?? ""
            let shape = (attributes["queryShapeHash"] as? String) ?? (attributes["queryHash"] as? String) ?? Self.shape(command)
            let trimmed = command.filter { !["lsid", "$clusterTime", "$db", "$readPreference", "txnNumber", "autocommit", "$audit", "$client", "mayBypassWriteBlocking"].contains($0.key) }
            return Slow(key: namespace + "|" + name + "|" + shape, namespace: namespace, command: name, plan: attributes["planSummary"] as? String, at: line.time, ms: ms,
                        docsExamined: (attributes["docsExamined"] as? NSNumber)?.doubleValue, keysExamined: (attributes["keysExamined"] as? NSNumber)?.doubleValue,
                        returned: (attributes["nreturned"] as? NSNumber)?.doubleValue, example: json(trimmed))
        }
    }

    /// A command's shape when the server names none: its filter's fields, or its pipeline's stages.
    static func shape(_ command: [String: Any]) -> String {
        if let filter = command["filter"] as? [String: Any] ?? command["q"] as? [String: Any] ?? command["query"] as? [String: Any] {
            return "{" + filter.keys.sorted().joined(separator: ",") + "}"
        }
        if let pipeline = command["pipeline"] as? [[String: Any]] {
            return pipeline.compactMap(\.keys.first).joined(separator: ",")
        }
        if let updates = command["updates"] as? [[String: Any]], let query = updates.first?["q"] as? [String: Any] {
            return "{" + query.keys.sorted().joined(separator: ",") + "}"
        }
        if let deletes = command["deletes"] as? [[String: Any]], let query = deletes.first?["q"] as? [String: Any] {
            return "{" + query.keys.sorted().joined(separator: ",") + "}"
        }
        return ""
    }

    static func slowFromProfile(_ entry: BSON.Document) -> Slow? {
        guard case .date(let ms)? = entry["ts"], let millis = entry["millis"]?.number else { return nil }
        let command = entry["command"]?.document ?? [:]
        let namespace = entry["ns"]?.stringValue ?? ""
        let name = command.keys.first ?? entry["op"]?.stringValue ?? "?"
        var shape = entry["queryShapeHash"]?.stringValue ?? entry["queryHash"]?.stringValue
        if shape == nil, let filter = (command["filter"] ?? command["q"])?.document { shape = "{" + filter.keys.sorted().joined(separator: ",") + "}" }
        return Slow(key: namespace + "|" + name + "|" + (shape ?? ""), namespace: namespace, command: name, plan: entry["planSummary"]?.stringValue,
                    at: Date(timeIntervalSince1970: Double(ms) / 1000), ms: millis, docsExamined: entry["docsExamined"]?.number,
                    keysExamined: entry["keysExamined"]?.number, returned: entry["nreturned"]?.number,
                    example: HealthShape.cut(trimmed(command).shell(width: 0)))
    }

    /// Slow operations of the same namespace, command and shape together.
    static func grouped(_ slow: [Slow], order: String) -> [[String: Any]] {
        var groups: [String: (first: Slow, slowest: Slow, count: Int, total: Double, last: Date, docs: Double, keys: Double, returned: Double)] = [:]
        for item in slow {
            if var group = groups[item.key] {
                group.count += 1
                group.total += item.ms
                if item.ms > group.slowest.ms { group.slowest = item }
                if item.at < group.first.at { group.first = item }
                group.last = max(group.last, item.at)
                group.docs += item.docsExamined ?? 0
                group.keys += item.keysExamined ?? 0
                group.returned += item.returned ?? 0
                groups[item.key] = group
            } else {
                groups[item.key] = (item, item, 1, item.ms, item.at, item.docsExamined ?? 0, item.keysExamined ?? 0, item.returned ?? 0)
            }
        }
        let sorted = groups.values.sorted { left, right in
            switch order {
            case "mean": left.total / Double(left.count) > right.total / Double(right.count)
            case "max": left.slowest.ms > right.slowest.ms
            case "calls": left.count > right.count
            default: left.total > right.total
            }
        }
        return sorted.map { group in
            HealthShape.object([
                "namespace": group.slowest.namespace, "command": group.slowest.command, "plan": group.slowest.plan,
                "calls": group.count, "total_ms": HealthShape.round(group.total), "mean_ms": HealthShape.round(group.total / Double(group.count)),
                "max_ms": HealthShape.round(group.slowest.ms), "docs_examined": HealthShape.round(group.docs), "keys_examined": HealthShape.round(group.keys),
                "returned": HealthShape.round(group.returned), "first": ToolPeriod.iso(group.first.at), "last": ToolPeriod.iso(group.last),
                "example": group.slowest.example,
            ])
        }
    }

    // MARK: Errors

    func errors(_ period: ToolPeriod, limit: Int, warnings: Bool) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = ["period": period.json]
        if let lines = await log(&notes) {
            Self.coverage(lines, period, &notes)
            answer["log"] = HealthShape.object([
                "source": "getLog global" + (topology == "sharded" ? " of this router (mongos); each shard's own log has its side" : ""),
                "entries": HealthShape.capped(Self.problems(lines, period, warnings: warnings), limit, "kinds of log entries", &notes),
            ])
        }
        if let status = await command(["serverStatus": .int32(1), "repl": .int32(0), "metrics": .int32(0), "locks": .int32(0), "wiredTiger": .int32(0)], &notes) {
            var asserts: [String: Any] = ["since": "the server's start"]
            for (key, value) in status["asserts"]?.document?.fields ?? [] { if let number = HealthShape.round(value.number) { asserts[key] = number } }
            answer["asserts"] = asserts
        }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    /// Errors, fatal ones and, when asked, warnings of the period, grouped by the log's id and message.
    static func problems(_ lines: [LogLine], _ period: ToolPeriod, warnings: Bool) -> [[String: Any]] {
        let severities: Set<String> = warnings ? ["F", "E", "W"] : ["F", "E"]
        var groups: [String: (line: LogLine, count: Int, first: Date, last: Date)] = [:]
        for line in lines where severities.contains(line.severity) && period.contains(line.time) {
            let key = "\(line.id ?? 0)|\(line.message)"
            if var group = groups[key] {
                group.count += 1
                group.first = min(group.first, line.time)
                if line.time >= group.last { group.last = line.time; group.line = line }
                groups[key] = group
            } else {
                groups[key] = (line, 1, line.time, line.time)
            }
        }
        let names = ["F": "fatal", "E": "error", "W": "warning"]
        return groups.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.last > $1.last }.map { group in
            HealthShape.object([
                "severity": names[group.line.severity] ?? group.line.severity, "component": group.line.component, "id": group.line.id,
                "message": group.line.message, "count": group.count, "first": ToolPeriod.iso(group.first), "last": ToolPeriod.iso(group.last),
                "details": json(group.line.attributes),
            ])
        }
    }
}
