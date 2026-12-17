import Foundation

/// The APM server's tools over a period as a whole (the user, 2026-12-17: errors, slow requests and status, each
/// its own command, and data for a period): `apm_status`, how services fared beside the period before; `apm_slow`,
/// the slowest operations and spans; `apm_timeline`, a service's requests in buckets. Elastic APM counts every
/// transaction it keeps; Jaeger keeps no metrics, so its answers are counted from a sample of the period's traces
/// and say so.
extension APMTools {
    // MARK: - Health

    /// How a service fared in a period; durations in microseconds.
    struct Health {
        var requests = 0
        var failures = 0
        /// Requests whose outcome is known, success or failure: what the failure rate is a share of. All of them when
        /// the backend doesn't tell.
        var outcomes: Int?
        var average: Double?
        var p95: Double?
        var p99: Double?
        var errors = 0

        /// In percent.
        var failureRate: Double? {
            let whole = outcomes.flatMap { $0 > 0 ? $0 : nil } ?? requests
            return whole > 0 ? Double(failures) / Double(whole) * 100 : nil
        }

        /// From a sample's durations.
        static func sampled(_ durations: [Double], failures: Int, errors: Int) -> Health {
            let sorted = durations.sorted()
            return Health(requests: sorted.count, failures: failures, average: sorted.isEmpty ? nil : sorted.reduce(0, +) / Double(sorted.count),
                          p95: APMTools.percentile(sorted, 95), p99: APMTools.percentile(sorted, 99), errors: errors)
        }

        /// For answers; `minutes` adds the requests per minute.
        func json(minutes: Double? = nil) -> JSON {
            var json: JSON = ["requests": requests, "errors": errors]
            if let minutes, minutes > 0 { json["per_minute"] = APMTools.decimal(Double(requests) / minutes) }
            if let rate = failureRate { json["failure_rate_pct"] = APMTools.decimal(rate) }
            if let average { json["avg_ms"] = APMTools.ms(average) }
            if let p95 { json["p95_ms"] = APMTools.ms(p95) }
            if let p99 { json["p99_ms"] = APMTools.ms(p99) }
            return json
        }

        /// Too few requests to tell a change from chance.
        static let enough = 10

        /// What got notably worse since `before`, in words: the failure rate doubled and up by a point or more, p95
        /// half as long again and 20 ms more, errors doubled to ten or more, or requests stopped.
        func worse(than before: Health) -> [String] {
            var changes: [String] = []
            if before.requests >= Self.enough, requests == 0 { changes.append("no requests, \(before.requests) before") }
            if requests >= Self.enough, before.requests >= Self.enough {
                if let now = failureRate, let then = before.failureRate, now >= 1, now - then >= 1, now >= then * 2 {
                    changes.append("failure rate \(APMTools.figure(then))% → \(APMTools.figure(now))%")
                }
                if let now = p95, let then = before.p95, now >= then * 1.5, now - then >= 20_000 {
                    changes.append("p95 \(APMTools.figure(then / 1000)) → \(APMTools.figure(now / 1000)) ms")
                }
            }
            if errors >= Self.enough, errors >= before.errors * 2 { changes.append("errors \(before.errors) → \(errors)") }
            return changes
        }
    }

    /// A service's health in a period and the one before it.
    struct ServiceHealth {
        var name: String
        var environments: [String] = []
        var now: Health
        var before: Health
        /// Jaeger's: how many traces it was counted from, and whether Jaeger had more.
        var sampled: Int?
        var capped = false
    }

    /// Two significant places or so: 1234, 56.7, 0.89.
    static func rounded(_ value: Double) -> Double {
        let scale: Double = abs(value) >= 100 ? 1 : abs(value) >= 10 ? 10 : 100
        return (value * scale).rounded() / scale
    }

    /// Rounded for an answer, written as it reads: JSONSerialization writes a double's every digit, 0.05 as
    /// 0.050000000000000003.
    static func decimal(_ value: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(rounded(value))) }

    static func ms(_ microseconds: Double) -> NSDecimalNumber { decimal(microseconds / 1000) }

    /// A number in words, rounded and without a trailing ".0".
    static func figure(_ value: Double) -> String {
        let value = rounded(value)
        return value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    /// The nearest-rank percentile of values sorted.
    static func percentile(_ sorted: [Double], _ percent: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((percent / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(sorted.count - 1, max(0, rank - 1))]
    }

    /// The period as long just before `period`.
    static func previous(_ period: ToolPeriod) -> ToolPeriod {
        ToolPeriod(start: period.start.addingTimeInterval(-period.duration), end: period.start)
    }

    /// The answer of apm_status: services that got worse first, then the busiest.
    static func status(_ services: [ServiceHealth], period: ToolPeriod, limit: Int) -> JSON {
        let minutes = period.duration / 60
        let rows = services.map { service -> (json: JSON, worse: Bool) in
            var json = service.now.json(minutes: service.capped ? nil : minutes)
            json["service"] = service.name
            if !service.environments.isEmpty { json["environments"] = service.environments }
            if service.before.requests > 0 || service.before.errors > 0 { json["previous"] = service.before.json() }
            if let sampled = service.sampled { json["sampled_traces"] = sampled }
            let worse = service.now.worse(than: service.before)
            if !worse.isEmpty { json["worse"] = worse }
            return (json, !worse.isEmpty)
        }.sorted { first, second in
            if first.worse != second.worse { return first.worse }
            let (one, other) = (first.json["requests"] as? Int ?? 0, second.json["requests"] as? Int ?? 0)
            return one != other ? one > other : (first.json["service"] as? String ?? "") < (second.json["service"] as? String ?? "")
        }
        var answer: JSON = ["period": period.json, "previous_period": previous(period).json, "services": rows.prefix(limit).map(\.json)]
        let worse = rows.filter(\.worse).compactMap { $0.json["service"] as? String }
        if !worse.isEmpty { answer["worse"] = worse }
        if rows.isEmpty { answer["note"] = "No requests or errors in the period or the one before it." }
        if rows.count > limit { answer["note"] = "\(rows.count - limit) quieter services left out: give service, or a larger limit." }
        return answer
    }

    // MARK: Elastic

    /// What apm_status and apm_timeline count in a bucket of transactions and errors.
    static var measures: JSON {
        [
            "transactions": ["filter": event("transaction"), "aggs": [
                "failures": ["filter": term("event.outcome", "failure")],
                "outcomes": ["filter": ["terms": ["event.outcome": ["success", "failure"]]]],
                "duration": ["avg": ["field": "transaction.duration.us"]],
                "percentiles": ["percentiles": ["field": "transaction.duration.us", "percents": [95, 99]]],
            ]] as JSON,
            "errors": ["filter": event("error")],
        ]
    }

    /// The health `measures` counted in a bucket.
    static func health(_ bucket: JSON?) -> Health {
        let transactions = bucket?["transactions"] as? JSON
        func count(_ object: JSON?, _ name: String) -> Int { (object?[name] as? JSON)?["doc_count"] as? Int ?? 0 }
        let percentiles = (transactions?["percentiles"] as? JSON)?["values"] as? JSON
        func percentile(_ percent: Double) -> Double? { percentiles?.first { Double($0.key) == percent }?.value as? Double }
        return Health(requests: transactions?["doc_count"] as? Int ?? 0, failures: count(transactions, "failures"), outcomes: count(transactions, "outcomes"),
                      average: (transactions?["duration"] as? JSON)?["value"] as? Double, p95: percentile(95), p99: percentile(99), errors: count(bucket, "errors"))
    }

    /// Transactions and errors of the query's service and environment in `period`.
    private static func clauses(_ query: Query, _ period: ToolPeriod) -> [JSON] {
        var clauses: [JSON] = [["terms": ["processor.event": ["transaction", "error"]]], range(period)]
        if let service = query.service { clauses.append(term("service.name", service)) }
        if let environment = query.environment { clauses.append(environmentClause(environment)) }
        return clauses
    }

    func elasticStatus(_ query: Query) async throws -> JSON {
        let period = query.period, before = Self.previous(period)
        let answer = try await search([
            "size": 0, "track_total_hits": false,
            "query": Self.filter(Self.clauses(query, ToolPeriod(start: before.start, end: period.end))),
            "aggs": ["services": [
                "terms": ["field": "service.name", "size": 500],
                "aggs": [
                    "environment": ["terms": ["field": "service.environment", "size": 10]],
                    "periods": ["filters": ["filters": ["now": Self.range(period), "before": Self.range(before, closed: false)]], "aggs": Self.measures],
                ] as JSON,
            ]],
        ])
        let services = Self.buckets(answer, "services").map { bucket in
            let periods = (bucket["periods"] as? JSON)?["buckets"] as? JSON
            return ServiceHealth(name: bucket["key"] as? String ?? "", environments: Self.keys(bucket, ["environment"]),
                                 now: Self.health(periods?["now"] as? JSON), before: Self.health(periods?["before"] as? JSON))
        }
        return Self.status(services, period: period, limit: query.limit)
    }

    func elasticSlow(_ query: Query, kind: String, spanType: String?) async throws -> JSON {
        let size = min(300, max(query.limit * 3, 30))
        func groups(_ event: String, name: String, duration: String, only more: [JSON], fields: [String]) -> JSON {
            var only = [Self.event(event)] + more
            if let minimum = query.minDurationMS { only.append(["range": [duration: ["gte": minimum * 1000]]]) }
            return ["filter": Self.filter(only), "aggs": ["groups": [
                // The slowest on average from every shard, then ordered by p95 here.
                "terms": ["field": name, "size": size, "order": ["average": "desc"]],
                "aggs": [
                    "average": ["avg": ["field": duration]],
                    "percentiles": ["percentiles": ["field": duration, "percents": [95]]],
                    "longest": ["max": ["field": duration]],
                    "total": ["sum": ["field": duration]],
                    "failures": ["filter": Self.term("event.outcome", "failure")],
                    "services": ["terms": ["field": "service.name", "size": 3]],
                    "slowest": ["top_hits": ["size": 1, "sort": [[duration: "desc"]], "_source": ["includes": fields]]],
                ] as JSON,
            ]]]
        }
        var aggs: JSON = [:]
        if kind != "spans" {
            aggs["transactions"] = groups("transaction", name: "transaction.name", duration: "transaction.duration.us", only: [],
                                          fields: ["trace.id", "transaction.type", "transaction.duration.us"])
        }
        if kind != "transactions" {
            aggs["spans"] = groups("span", name: "span.name", duration: "span.duration.us", only: spanType.map { [Self.term("span.type", $0)] } ?? [],
                                   fields: ["trace.id", "span.type", "span.subtype", "span.duration.us", "span.db.statement", "span.destination.service.resource",
                                            "url.original", "span.http.url.original", "transaction.name"])
        }
        var clauses: [JSON] = [["terms": ["processor.event": kind == "both" ? ["transaction", "span"] : [kind == "spans" ? "span" : "transaction"]]], Self.range(query.period)]
        if let service = query.service { clauses.append(Self.term("service.name", service)) }
        if let environment = query.environment { clauses.append(Self.environmentClause(environment)) }
        let answer = try await search(["size": 0, "track_total_hits": false, "query": Self.filter(clauses), "aggs": aggs])

        var result: JSON = ["period": query.period.json]
        var notes: [String] = []
        for name in ["transactions", "spans"] where aggs[name] != nil {
            let buckets = (((answer["aggregations"] as? JSON)?[name] as? JSON)?["groups"] as? JSON)?["buckets"] as? [JSON] ?? []
            let rows = buckets.map { Self.slowGroup($0, span: name == "spans") }.sorted { $0.p95 > $1.p95 }
            result[name] = rows.prefix(query.limit).map(\.json)
            if rows.count > query.limit { notes.append("\(rows.count - query.limit) more \(name) left out: a larger limit or min_duration_ms.") }
        }
        if !notes.isEmpty { result["note"] = notes.joined(separator: " ") }
        return result
    }

    /// A group of transactions or spans by name, and its p95 in microseconds to order by.
    static func slowGroup(_ bucket: JSON, span: Bool) -> (json: JSON, p95: Double) {
        let sample = (((bucket["slowest"] as? JSON)?["hits"] as? JSON)?["hits"] as? [JSON])?.first?["_source"] as? JSON ?? [:]
        let p95 = ((bucket["percentiles"] as? JSON)?["values"] as? JSON)?.values.compactMap { $0 as? Double }.first
        func value(_ name: String) -> Double? { (bucket[name] as? JSON)?["value"] as? Double }
        var group: JSON = ["name": bucket["key"] ?? "", "count": bucket["doc_count"] ?? 0]
        let services = keys(bucket, ["services"])
        if services.count == 1 { group["service"] = services[0] } else if !services.isEmpty { group["services"] = services }
        if let average = value("average") { group["avg_ms"] = ms(average) }
        if let p95 { group["p95_ms"] = ms(p95) }
        if let longest = value("longest") { group["max_ms"] = ms(longest) }
        if let failures = (bucket["failures"] as? JSON)?["doc_count"] as? Int, failures > 0 { group["failures"] = failures }
        if let trace = string(sample, "trace.id") { group["slowest_trace_id"] = trace }
        if span {
            if let total = value("total") { group["total_ms"] = ms(total) }
            let kind = [string(sample, "span.type"), string(sample, "span.subtype")].compactMap { $0 }.joined(separator: "/")
            if !kind.isEmpty { group["type"] = kind }
            if let statement = string(sample, "span.db.statement") { group["statement"] = clip(statement) }
            if let url = string(sample, "url.original") ?? string(sample, "span.http.url.original") { group["url"] = clip(url) }
            if let destination = string(sample, "span.destination.service.resource") { group["destination"] = destination }
            if let transaction = string(sample, "transaction.name") { group["in"] = transaction }
        } else if let type = string(sample, "transaction.type") {
            group["type"] = type
        }
        return (group, p95 ?? value("average") ?? 0)
    }

    func elasticTimeline(_ query: Query, interval: TimeInterval) async throws -> JSON {
        var clauses = Self.clauses(query, query.period)
        if let operation = query.operation { clauses.append(Self.term("transaction.name", operation)) }
        let answer = try await search([
            "size": 0, "track_total_hits": false,
            "query": Self.filter(clauses),
            "aggs": Self.measures.merging(["timeline": [
                "date_histogram": ["field": "@timestamp", "fixed_interval": "\(Int(interval))s", "min_doc_count": 0,
                                   "extended_bounds": ["min": query.period.startMilliseconds, "max": query.period.endMilliseconds]] as JSON,
                "aggs": Self.measures,
            ] as JSON]) { own, _ in own },
        ])
        let rows = Self.buckets(answer, "timeline").compactMap { bucket -> (Date, Health)? in
            guard let key = (bucket["key"] as? NSNumber)?.doubleValue else { return nil }
            return (Date(timeIntervalSince1970: key / 1000), Self.health(bucket))
        }
        return Self.timeline(rows, total: Self.health(answer["aggregations"] as? JSON), period: query.period, interval: interval)
    }

    /// A bucket's length: the one given (30s, 5m, 1h), or one that cuts the period into 20 to 60.
    static func interval(_ period: ToolPeriod, _ given: String?) throws -> TimeInterval {
        let most = 200
        if let given {
            guard let seconds = ToolPeriod.span(given.lowercased()).map({ $0.rounded() }), seconds >= 1 else {
                throw KafkaTools.Problem("interval is a span such as 30s, 1m, 5m, 1h or 1d; not \(given).")
            }
            let count = Int((period.duration / seconds).rounded(.up))
            guard count <= most else {
                throw KafkaTools.Problem("An interval of \(given) cuts the period into \(count) buckets; \(most) at most: a longer interval or a shorter period.")
            }
            return seconds
        }
        let steps: [TimeInterval] = [10, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400, 604_800]
        let step = steps.first { period.duration / $0 <= 60 } ?? 604_800
        guard period.duration / step <= Double(most) else { throw KafkaTools.Problem("The period is too long for a timeline: \(most) weeks at most.") }
        return step
    }

    /// 60 → "1m", 5400 → "90m".
    static func label(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        for (unit, size) in [("w", 604_800), ("d", 86400), ("h", 3600), ("m", 60)] where whole % size == 0 { return "\(whole / size)\(unit)" }
        return "\(whole)s"
    }

    /// The answer of apm_timeline: a row a bucket, columns named once.
    static func timeline(_ rows: [(Date, Health)], total: Health, period: ToolPeriod, interval: TimeInterval) -> JSON {
        [
            "period": period.json,
            "interval": label(interval),
            "columns": ["at", "requests", "failures", "errors", "avg_ms", "p95_ms"],
            "rows": rows.map { at, health -> [Any] in
                [ToolPeriod.iso(at), health.requests, health.failures, health.errors, health.average.map(ms) ?? NSNull(), health.p95.map(ms) ?? NSNull()]
            },
            "total": total.json(minutes: period.duration / 60),
        ]
    }

    // MARK: Jaeger

    /// The spans with which `service` takes a request: its own spans whose parent isn't its own — a trace's root,
    /// or a call from another service.
    static func entries(_ trace: JaegerTrace, of service: String) -> [Span] {
        let services = Dictionary(trace.spans.map { ($0.id, $0.service) }) { first, _ in first }
        return trace.spans.filter { $0.service == service && $0.parent.flatMap { services[$0] } != service }
    }

    /// A trace sample's requests to `service` in `period` and its spans that failed, of one environment and operation
    /// when asked.
    static func sample(_ traces: [JaegerTrace], service: String, period: ToolPeriod, environment: String?, operation: String? = nil)
        -> (requests: [Span], failed: [Span]) {
        var requests: [Span] = [], failed: [Span] = []
        for trace in traces {
            let entries = entries(trace, of: service)
            // An operation's failures are those of the traces it took.
            if let operation, !entries.contains(where: { $0.name == operation }) { continue }
            let ids = Set(entries.map(\.id))
            for span in trace.spans where span.service == service && matches(span.environment, environment)
                && period.contains(Date(timeIntervalSince1970: span.start / 1_000_000)) {
                if ids.contains(span.id), operation == nil || span.name == operation { requests.append(span) }
                if span.error != nil { failed.append(span) }
            }
        }
        return (requests, failed)
    }

    static func health(_ requests: [Span], failed: [Span]) -> Health {
        .sampled(requests.map(\.duration), failures: requests.filter { $0.error != nil }.count, errors: failed.count)
    }

    /// Traces read for a period's sample of one service.
    static let sampleSize = 200

    func jaegerStatus(_ query: Query) async throws -> JSON {
        let period = query.period, before = Self.previous(period)
        var names: [String]
        var left = 0
        if let service = query.service {
            names = [service]
        } else {
            let all = try await jaegerServices()
            names = Array(all.prefix(query.limit))
            left = all.count - names.count
        }
        let services = try await withThrowingTaskGroup(of: ServiceHealth.self) { group in
            for name in names {
                group.addTask {
                    var asked = Query(service: name, environment: query.environment, period: period, limit: Self.sampleSize)
                    let now = try await jaegerSearch(asked)
                    asked.period = before
                    let earlier = try await jaegerSearch(asked)
                    let current = Self.sample(now.traces, service: name, period: period, environment: query.environment)
                    let previous = Self.sample(earlier.traces, service: name, period: before, environment: query.environment)
                    return ServiceHealth(name: name, environments: Self.environments(current.requests), now: Self.health(current.requests, failed: current.failed),
                                         before: Self.health(previous.requests, failed: previous.failed), sampled: now.traces.count, capped: now.capped)
                }
            }
            var services: [ServiceHealth] = []
            for try await service in group where service.now.requests > 0 || service.now.errors > 0 || service.before.requests > 0 { services.append(service) }
            return services
        }
        var answer = Self.status(services, period: period, limit: names.count)
        var sample = "Counted from up to \(Self.sampleSize) traces of each service in each period, as Jaeger keeps no metrics."
        if services.contains(where: \.capped) {
            sample += " Where Jaeger had more (no per_minute), they're the latest of the period: a shorter period counts all."
        }
        answer["sample"] = sample
        if left > 0 { answer["note"] = "\(left) more services not read: give service, or a larger limit (20 at most)." }
        return answer
    }

    /// A sampled group of spans by name, for apm_slow.
    struct SlowGroup {
        var name: String
        var service: String
        var durations: [Double] = []
        var failures = 0
        var slowest: (duration: Double, trace: String, detail: String?)?

        mutating func add(_ span: Span, trace: String) {
            durations.append(span.duration)
            if span.error != nil { failures += 1 }
            if span.duration > slowest?.duration ?? -1 { slowest = (span.duration, trace, span.details.first) }
        }

        func json(span: Bool) -> (json: JSON, p95: Double) {
            let sorted = durations.sorted()
            let p95 = APMTools.percentile(sorted, 95) ?? 0
            var json: JSON = ["name": name, "service": service, "count": sorted.count, "avg_ms": APMTools.ms(sorted.reduce(0, +) / Double(max(1, sorted.count))),
                              "p95_ms": APMTools.ms(p95), "max_ms": APMTools.ms(sorted.last ?? 0)]
            if span { json["total_ms"] = APMTools.ms(sorted.reduce(0, +)) }
            if failures > 0 { json["failures"] = failures }
            if let slowest {
                json["slowest_trace_id"] = slowest.trace
                if let detail = slowest.detail { json["detail"] = detail }
            }
            return (json, p95)
        }
    }

    func jaegerSlow(_ query: Query, kind: String) async throws -> JSON {
        let service = query.service ?? ""
        var asked = query
        asked.limit = 500
        let (traces, capped) = try await jaegerSearch(asked)
        let minimum = query.minDurationMS.map { Double($0) * 1000 } ?? 0
        var operations: [String: SlowGroup] = [:], spans: [String: SlowGroup] = [:]
        for trace in traces {
            let entries = Set(Self.entries(trace, of: service).map(\.id))
            for span in trace.spans where span.duration >= minimum && Self.matches(span.environment, query.environment)
                && query.period.contains(Date(timeIntervalSince1970: span.start / 1_000_000)) {
                if entries.contains(span.id) {
                    operations[span.name, default: SlowGroup(name: span.name, service: span.service)].add(span, trace: trace.id)
                } else {
                    spans[span.service + "\u{1}" + span.name, default: SlowGroup(name: span.name, service: span.service)].add(span, trace: trace.id)
                }
            }
        }
        var result: JSON = ["period": query.period.json]
        var notes: [String] = []
        for (name, groups) in [("transactions", operations), ("spans", spans)] where kind == "both" || kind == name {
            let rows = groups.values.map { $0.json(span: name == "spans") }.sorted { $0.p95 > $1.p95 }
            result[name] = rows.prefix(query.limit).map(\.json)
            if rows.count > query.limit { notes.append("\(rows.count - query.limit) more \(name) left out: a larger limit or min_duration_ms.") }
        }
        if !notes.isEmpty { result["note"] = notes.joined(separator: " ") }
        result["sample"] = "Counted from \(traces.count) traces of \(service)\(capped ? ", as many as Jaeger gives at once — the latest of the period: a shorter period or min_duration_ms reads all" : "")."
        return result
    }

    func jaegerTimeline(_ query: Query, interval: TimeInterval) async throws -> JSON {
        let service = query.service ?? ""
        var asked = query
        asked.limit = 1500
        let (traces, capped) = try await jaegerSearch(asked)
        let (requests, failed) = Self.sample(traces, service: service, period: query.period, environment: query.environment, operation: query.operation)
        // Buckets on whole intervals since 1970, as Elasticsearch puts them.
        let first = (query.period.start.timeIntervalSince1970 / interval).rounded(.down) * interval
        let count = max(1, Int(((query.period.end.timeIntervalSince1970 - first) / interval).rounded(.up)))
        func index(_ span: Span) -> Int { min(count - 1, max(0, Int((span.start / 1_000_000 - first) / interval))) }
        var bucketed = Array(repeating: (requests: [Span](), failed: [Span]()), count: count)
        for span in requests { bucketed[index(span)].requests.append(span) }
        for span in failed { bucketed[index(span)].failed.append(span) }
        let rows = bucketed.enumerated().map { offset, bucket in
            (Date(timeIntervalSince1970: first + Double(offset) * interval), Self.health(bucket.requests, failed: bucket.failed))
        }
        var answer = Self.timeline(rows, total: Self.health(requests, failed: failed), period: query.period, interval: interval)
        var sample = "Counted from \(traces.count) traces, as Jaeger keeps no metrics."
        if capped, let earliest = requests.map(\.start).min() {
            sample += " Jaeger had more and gave the latest: buckets before \(Self.iso(microseconds: earliest)) are missing theirs; a shorter period counts all."
        }
        answer["sample"] = sample
        return answer
    }
}
