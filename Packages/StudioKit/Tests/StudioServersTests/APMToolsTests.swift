import Foundation
import MCP
@testable import StudioServers
import Testing

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

/// Answers by path, and keeps what was asked.
private final class Stub: @unchecked Sendable {
    let lock = NSLock()
    var requests: [URLRequest] = []
    let answers: [String: (Int, Any)]

    init(_ answers: [String: (Int, Any)]) { self.answers = answers }

    var fetch: APMTools.Fetch {
        { request in
            self.lock.withLock { self.requests.append(request) }
            let path = request.url?.path(percentEncoded: false) ?? ""
            guard let (status, body) = self.answers[path] else { return (Data("{}".utf8), 404) }
            return (try JSONSerialization.data(withJSONObject: body), status)
        }
    }

    func body(_ index: Int) -> [String: Any] {
        lock.withLock { requests[index].httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
    }
}

/// The answer's JSON object.
private func object(_ result: CallTool.Result) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text(result).utf8)) as? [String: Any]) ?? [:]
}

/// The @timestamp range among a search's filters, in milliseconds.
private func timestamps(_ body: [String: Any]) -> (gte: Int64, lte: Int64)? {
    let filters = ((body["query"] as? [String: Any])?["bool"] as? [String: Any])?["filter"] as? [[String: Any]] ?? []
    for filter in filters {
        if let range = (filter["range"] as? [String: Any])?["@timestamp"] as? [String: Any],
           let gte = (range["gte"] as? NSNumber)?.int64Value, let lte = (range["lte"] as? NSNumber)?.int64Value { return (gte, lte) }
    }
    return nil
}

private func milliseconds(_ iso: String) -> Int64 {
    Int64((try! Date(iso, strategy: .iso8601)).timeIntervalSince1970 * 1000)
}

private nonisolated(unsafe) let jaegerTrace: [String: Any] = [
    "traceID": "abc123",
    "processes": ["p1": ["serviceName": "shop"], "p2": ["serviceName": "billing"]],
    "spans": [
        ["spanID": "s1", "operationName": "POST /order", "processID": "p1", "startTime": 1_700_000_000_000_000, "duration": 120_000, "references": [],
         "tags": [["key": "span.kind", "value": "server"], ["key": "http.method", "value": "POST"], ["key": "http.url", "value": "/order"],
                  ["key": "http.status_code", "value": 500], ["key": "error", "value": true]]],
        ["spanID": "s2", "operationName": "charge", "processID": "p2", "startTime": 1_700_000_000_010_000, "duration": 90_000,
         "references": [["refType": "CHILD_OF", "traceID": "abc123", "spanID": "s1"]],
         "tags": [["key": "otel.status_code", "value": "ERROR"]],
         "logs": [["timestamp": 1_700_000_000_090_000, "fields": [["key": "event", "value": "exception"], ["key": "exception.type", "value": "CardDeclined"],
                                                                   ["key": "exception.message", "value": "card declined"]]]]],
        ["spanID": "s3", "operationName": "SELECT orders", "processID": "p1", "startTime": 1_700_000_000_002_000, "duration": 4_000,
         "references": [["refType": "CHILD_OF", "traceID": "abc123", "spanID": "s1"]],
         "tags": [["key": "db.statement", "value": "SELECT * FROM orders WHERE id = ?"]]],
    ],
]

@Test func jaegerIsFoundAndReadIntoTheSameShape() async throws {
    let stub = Stub([
        "/jaeger/api/services": (200, ["data": ["shop", "billing", "jaeger-all-in-one"], "total": 3]),
        "/jaeger/api/services/shop/operations": (200, ["data": ["POST /order", "GET /cart"]]),
        "/jaeger/api/traces": (200, ["data": [jaegerTrace]]),
        "/jaeger/api/traces/abc123": (200, ["data": [jaegerTrace]]),
    ])
    #expect(await APMTools.detect(url: "jaeger.local:16686/jaeger/", fetch: stub.fetch) == .jaeger)
    let tools = APMTools(backend: .jaeger, url: "jaeger.local:16686/jaeger/", token: "t", fetch: stub.fetch)
    #expect(text(await tools.call("apm_services", [:])).contains("\"billing\""))
    #expect(!text(await tools.call("apm_services", [:])).contains("jaeger-all-in-one"))
    #expect(text(await tools.call("apm_operations", ["service": "shop"])).contains("GET /cart"))

    let found = text(await tools.call("apm_find_traces", ["service": "shop", "errors_only": true, "min_duration_ms": 100, "since": "2h"]))
    #expect(found.contains("\"trace_id\":\"abc123\"") && found.contains("\"duration_ms\":120") && found.contains("\"failed\":true"), "\(found)")
    let asked = try #require(stub.lock.withLock { stub.requests.last?.url })
    let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: asked, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(query["service"] == "shop" && query["minDuration"] == "100ms" && query["tags"] == #"{"error":"true"}"#)
    #expect((Int(query["end"] ?? "") ?? 0) - (Int(query["start"] ?? "") ?? 0) == 7200 * 1_000_000)
    #expect(stub.lock.withLock { stub.requests.last?.value(forHTTPHeaderField: "Authorization") } == "Bearer t")
    #expect(text(await tools.call("apm_find_traces", [:])).contains("Give service"))

    let tree = text(await tools.call("apm_trace", ["trace_id": "abc123"]))
    let lines = tree.split(separator: "\n").map(String.init)
    #expect(lines[0] == "3 spans, 120 ms, services: billing, shop, 2 with errors", "\(tree)")
    #expect(lines[1].hasPrefix("POST /order [shop · server] 120 ms at +0.0 ms ✗ 500"), "\(tree)")
    #expect(lines.contains { $0.hasPrefix("  SELECT orders [shop] 4.0 ms at +2.0 ms") }, "\(tree)")
    #expect(lines.contains { $0.contains("SELECT * FROM orders WHERE id = ?") })
    #expect(lines.contains { $0.hasPrefix("  charge [billing] 90 ms at +10 ms ✗ CardDeclined: card declined") }, "\(tree)")
    #expect(tree.firstRange(of: "SELECT orders")!.lowerBound < tree.firstRange(of: "charge")!.lowerBound)

    let errors = text(await tools.call("apm_errors", ["service": "shop"]))
    #expect(errors.contains("CardDeclined: card declined") && errors.contains("\"operation\":\"charge\""), "\(errors)")
}

@Test func elasticAPMIsAskedThroughElasticsearch() async throws {
    let source: [String: Any] = ["@timestamp": "2026-12-07T10:00:00.000Z", "processor": ["event": "transaction"], "service": ["name": "shop"],
                                 "trace": ["id": "t1"], "transaction": ["id": "tx1", "name": "POST /order", "type": "request", "duration": ["us": 250_000], "result": "HTTP 5xx"],
                                 "event": ["outcome": "failure"], "timestamp": ["us": 1_700_000_000_000_000]]
    let span: [String: Any] = ["@timestamp": "2026-12-07T10:00:00.010Z", "processor": ["event": "span"], "service": ["name": "shop"], "parent": ["id": "tx1"],
                               "trace": ["id": "t1"], "span": ["id": "sp1", "name": "SELECT FROM orders", "type": "db", "subtype": "postgresql",
                                                               "duration": ["us": 30_000], "db": ["statement": "SELECT * FROM orders"]],
                               "timestamp": ["us": 1_700_000_000_010_000]]
    // Dotted keys, as some ingest pipelines leave them.
    let error: [String: Any] = ["@timestamp": "2026-12-07T10:00:00.200Z", "processor.event": "error", "service.name": "shop", "parent.id": "sp1",
                                "trace.id": "t1", "error": ["exception": [["type": "PSQLException", "message": "deadlock detected"]]],
                                "timestamp.us": 1_700_000_000_200_000]
    let path = "/traces-apm*,logs-apm.error*,apm-*/_search"
    let stub = Stub([path: (200, ["hits": ["hits": [["_source": source], ["_source": span], ["_source": error]]],
                                  "aggregations": ["services": ["buckets": [["key": "shop", "doc_count": 42, "failures": ["doc_count": 3], "duration": ["value": 12_345.0],
                                                                            "environment": ["buckets": [["key": "prod"]]]]]]]])])
    #expect(await APMTools.detect(url: "https://es:9200", fetch: stub.fetch) == .elastic)
    let tools = APMTools(backend: .elastic, url: "https://es:9200", apiKey: "a2V5", fetch: stub.fetch)
    #expect(tools.tools.first { $0.name == "apm_find_traces" }.map { "\($0.inputSchema)".contains("required") } == false)

    let services = text(await tools.call("apm_services", ["since": "6h"]))
    #expect(services.contains("\"avg_ms\":12.3") && services.contains("\"failures\":3") && services.contains("prod"), "\(services)")
    let asked = stub.body(stub.requests.count - 1)
    // since alone is still a span back from now, as before since and until.
    let lookback = try #require(timestamps(asked))
    #expect(lookback.lte - lookback.gte == 6 * 3_600_000 && "\(asked)".contains("service.name"), "\(asked)")
    #expect(stub.lock.withLock { stub.requests.last?.value(forHTTPHeaderField: "Authorization") } == "ApiKey a2V5")
    #expect(stub.lock.withLock { stub.requests.last?.url?.query()?.contains("ignore_unavailable=true") } == true)

    let traces = text(await tools.call("apm_find_traces", ["errors_only": true, "sort": "slowest", "min_duration_ms": 200]))
    #expect(traces.contains("\"trace_id\":\"t1\"") && traces.contains("\"duration_ms\":250") && traces.contains("HTTP 5xx"), "\(traces)")
    let search = "\(stub.body(stub.requests.count - 1))"
    #expect(search.contains("failure") && search.contains("200000") && search.contains("parent.id"), "\(search)")

    let tree = text(await tools.call("apm_trace", ["trace_id": "t1"]))
    let lines = tree.split(separator: "\n").map(String.init)
    #expect(lines[0] == "2 spans, 250 ms, services: shop, 2 with errors", "\(tree)")
    #expect(lines[1] == "POST /order [shop · request] 250 ms at +0.0 ms ✗ HTTP 5xx", "\(tree)")
    #expect(lines[2] == "  SELECT FROM orders [shop · db/postgresql] 30 ms at +10 ms ✗ PSQLException: deadlock detected", "\(tree)")
    #expect(lines[3].hasSuffix("SELECT * FROM orders"))

    #expect(text(await tools.call("apm_find_traces", ["since": "soon"])).contains("Can't read \"soon\""))
}

@Test func apmSettingsAreReadAsGiven() throws {
    #expect(APMTools.address(" jaeger:16686/ ") == "http://jaeger:16686")
    #expect(APMTools.authorization(apiKey: nil, token: nil, username: "elastic", password: "pw") == "Basic " + Data("elastic:pw".utf8).base64EncodedString())
    #expect(APMTools.authorization(apiKey: "ApiKey x", token: "t", username: nil, password: nil) == "ApiKey x")
    let hour = ToolPeriod(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 3600))
    #expect(try APMTools.interval(hour, nil) == 60 && APMTools.label(60) == "1m" && APMTools.label(5400) == "90m")
    #expect(try APMTools.interval(ToolPeriod(start: hour.start, end: Date(timeIntervalSince1970: 86400)), nil) == 1800)
    #expect(try APMTools.interval(hour, "5m") == 300)
    #expect(throws: KafkaTools.Problem.self) { try APMTools.interval(hour, "1s") }
    #expect(throws: KafkaTools.Problem.self) { try APMTools.interval(hour, "often") }
    #expect(APMTools.field(["a": ["b.c": ["d": 1]]], "a.b.c.d") as? Int == 1)
}

/// `STUDIO_APM_LIVE` is a Jaeger or Elasticsearch address and a trace id in it, read without credentials, such as a
/// local jaegertracing/all-in-one that was sent an OpenTelemetry trace.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_APM_LIVE"] != nil))
func apmToolsReadALiveBackend() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_APM_LIVE"]!.split(separator: " ").map(String.init)
    let tools = APMTools(backend: await APMTools.detect(url: parts[0]), url: parts[0])
    let services = text(await tools.call("apm_services", [:]))
    let service = try #require((try JSONSerialization.jsonObject(with: Data(services.utf8)) as? [Any])?.first.flatMap { ($0 as? String) ?? ($0 as? [String: Any])?["name"] as? String }, "\(services)")
    let operations = await tools.call("apm_operations", ["service": .string(service)])
    #expect(operations.isError != true, "\(text(operations))")
    let traces = await tools.call("apm_find_traces", ["service": .string(service), "since": "1d"])
    #expect(text(traces).contains("trace_id"), "\(text(traces))")
    let tree = text(await tools.call("apm_trace", ["trace_id": .string(parts[1])]))
    #expect(tree.contains("spans, "), "\(tree)")
    print(tree)
    print(text(await tools.call("apm_errors", ["service": .string(service)])))
}

/// A Jaeger trace of one service in one environment, kept as OpenTelemetry's resource keeps it: on the process.
private func environmentTrace(_ id: String, _ environment: String, key: String = "deployment.environment.name", failed: Bool = false) -> [String: Any] {
    [
        "traceID": id,
        "processes": ["p1": ["serviceName": "checkout", "tags": [["key": key, "value": environment]]]],
        "spans": [["spanID": id + "-s", "operationName": "POST /pay", "processID": "p1", "startTime": 1_700_000_000_000_000, "duration": 50_000, "references": [],
                   "tags": failed ? [["key": "error", "value": true], ["key": "otel.status_description", "value": "declined in \(environment)"]] : []]],
    ]
}

@Test func jaegerTracesAreToldApartByEnvironment() async throws {
    let production = environmentTrace("p1", "production", failed: true)
    let preproduction = environmentTrace("pp1", "preproduction", key: "deployment.environment", failed: true)
    let test = environmentTrace("t1", "test", failed: true)
    let stub = Stub([
        "/api/traces": (200, ["data": [production, preproduction, test]]),
        "/api/traces/p1": (200, ["data": [production]]),
    ])
    let tools = APMTools(backend: .jaeger, url: "http://jaeger:16686", fetch: stub.fetch)

    let all = text(await tools.call("apm_find_traces", ["service": "checkout"]))
    #expect(all.contains("\"environment\":\"production\"") && all.contains("\"environment\":\"preproduction\"") && all.contains("\"environment\":\"test\""), "\(all)")
    let onlyTest = text(await tools.call("apm_find_traces", ["service": "checkout", "environment": "Test"]))
    #expect(onlyTest.contains("\"trace_id\":\"t1\"") && !onlyTest.contains("\"p1\"") && !onlyTest.contains("\"pp1\""), "\(onlyTest)")
    // More is read, as the filter is ours.
    let asked = try #require(stub.lock.withLock { stub.requests.last?.url })
    #expect(URLComponents(url: asked, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "limit" }?.value == "100")

    let tree = text(await tools.call("apm_trace", ["trace_id": "p1"]))
    #expect(tree.hasPrefix("1 spans, 50 ms, services: checkout, environment: production, 1 with errors"), "\(tree)")

    let errors = text(await tools.call("apm_errors", ["service": "checkout", "environment": "preproduction"]))
    #expect(errors.contains("declined in preproduction") && !errors.contains("declined in production") && !errors.contains("declined in test"), "\(errors)")
    #expect(errors.contains("\"environments\":[\"preproduction\"]"), "\(errors)")
}

@Test func elasticTracesCarryAndFilterTheirEnvironment() async throws {
    func source(_ id: String, _ event: String, _ fields: [String: Any]) -> [String: Any] {
        ["@timestamp": "2026-12-17T10:00:00.000Z", "processor": ["event": event], "service": ["name": "checkout"], "trace": ["id": "t1"],
         "event": ["outcome": "success"], "timestamp": ["us": 1_700_000_000_000_000]].merging(fields) { $1 }
    }
    // The transaction in production by Elastic's own field; a span of a service OpenTelemetry sent, its environment a
    // resource attribute; an error by the older name.
    let transaction = source("tx", "transaction", ["service": ["name": "checkout", "environment": "production"],
                                                   "transaction": ["id": "tx1", "name": "POST /pay", "type": "request", "duration": ["us": 80_000]]])
    let span = source("sp", "span", ["parent": ["id": "tx1"], "resource": ["attributes": ["deployment.environment.name": "test"]],
                                     "span": ["id": "sp1", "name": "GET /stock", "type": "external", "duration": ["us": 20_000]],
                                     "timestamp": ["us": 1_700_000_000_005_000]])
    let error = source("er", "error", ["parent": ["id": "sp1"], "deployment": ["environment": "preproduction"],
                                       "error": ["exception": [["type": "Timeout", "message": "stock timed out"]]]])
    let path = "/traces-apm*,logs-apm.error*,apm-*/_search"
    let stub = Stub([path: (200, ["hits": ["hits": [["_source": transaction], ["_source": span], ["_source": error]]],
                                  "aggregations": ["groups": ["buckets": [["key": "g1", "doc_count": 4, "environment": ["buckets": [["key": "production"], ["key": "test"]]],
                                                                          "sample": ["hits": ["hits": [["_source": error]]]]]]]]])])
    let tools = APMTools(backend: .elastic, url: "https://es:9200", fetch: stub.fetch)

    let traces = text(await tools.call("apm_find_traces", ["service": "checkout", "environment": "production"]))
    #expect(traces.contains("\"environment\":\"production\""), "\(traces)")
    let search = "\(stub.body(stub.requests.count - 1))"
    for field in ["service.environment", "deployment.environment.name", "deployment.environment"] { #expect(search.contains(field), "\(search)") }
    #expect(search.contains("case_insensitive") && search.contains("production"), "\(search)")

    // Two environments in one trace: each span says its own (the error belongs to its span).
    let tree = text(await tools.call("apm_trace", ["trace_id": "t1"]))
    let lines = tree.split(separator: "\n").map(String.init)
    #expect(lines[0].contains("environments: production, test,"), "\(tree)")
    #expect(lines[1].hasPrefix("POST /pay [checkout · request · production]"), "\(tree)")
    #expect(lines[2].hasPrefix("  GET /stock [checkout · external · test]"), "\(tree)")

    let errors = text(await tools.call("apm_errors", ["environment": "test"]))
    #expect(errors.contains("\"environments\":[\"production\",\"test\"]"), "\(errors)")
    #expect("\(stub.body(stub.requests.count - 1))".contains("case_insensitive"))
    // Jaeger has no environment to list services by; Elastic's services and operations take one.
    #expect(tools.tools.first { $0.name == "apm_services" }.map { "\($0.inputSchema)".contains("environment") } == true)
    #expect(APMTools(backend: .jaeger, url: "j", fetch: stub.fetch).tools.first { $0.name == "apm_services" }.map { "\($0.inputSchema)".contains("environment") } == false)
}

// MARK: - Status, slowest, timeline

private let hour: [String: Value] = ["since": "2026-12-17T09:00:00Z", "until": "2026-12-17T10:00:00Z"]
private let elasticPath = "/traces-apm*,logs-apm.error*,apm-*/_search"

/// What apm_status and apm_timeline count in a bucket, as Elasticsearch answers it.
private func measures(_ requests: Int, failures: Int = 0, average: Double? = nil, p95: Double? = nil, p99: Double? = nil, errors: Int = 0) -> [String: Any] {
    func value(_ number: Double?) -> Any { number ?? NSNull() }
    return ["doc_count": requests,
     "transactions": ["doc_count": requests, "failures": ["doc_count": failures], "outcomes": ["doc_count": requests],
                      "duration": ["value": value(average)], "percentiles": ["values": ["95.0": value(p95), "99.0": value(p99)]]] as [String: Any],
     "errors": ["doc_count": errors]]
}

@Test func elasticStatusComparesWithThePeriodBefore() async throws {
    func service(_ name: String, now: [String: Any], before: [String: Any]) -> [String: Any] {
        ["key": name, "doc_count": 1, "environment": ["buckets": [["key": "production"]]], "periods": ["buckets": ["now": now, "before": before]]]
    }
    let stub = Stub([elasticPath: (200, ["aggregations": ["services": ["buckets": [
        service("calm", now: measures(200, failures: 2, average: 40_000, p95: 90_000, p99: 120_000, errors: 1),
                before: measures(200, failures: 2, average: 40_000, p95: 90_000, p99: 120_000, errors: 1)),
        service("shop", now: measures(100, failures: 10, average: 50_000, p95: 300_000, p99: 500_000, errors: 12),
                before: measures(100, failures: 1, average: 45_000, p95: 100_000, p99: 150_000, errors: 2)),
        service("idle", now: measures(0), before: measures(50, average: 10_000, p95: 20_000, p99: 30_000)),
    ]]]])])
    let tools = APMTools(backend: .elastic, url: "https://es:9200", fetch: stub.fetch)
    let answer = object(await tools.call("apm_status", hour.merging(["environment": "production"]) { $1 }))
    let services = try #require(answer["services"] as? [[String: Any]], "\(answer)")
    #expect(services.map { $0["service"] as? String } == ["shop", "idle", "calm"], "\(answer)")
    #expect(answer["worse"] as? [String] == ["shop", "idle"])
    let shop = services[0]
    #expect(shop["requests"] as? Int == 100 && shop["per_minute"] as? Double == 1.67 && shop["failure_rate_pct"] as? Double == 10, "\(shop)")
    #expect(shop["p95_ms"] as? Double == 300 && shop["p99_ms"] as? Double == 500 && shop["errors"] as? Int == 12 && shop["environments"] as? [String] == ["production"])
    #expect(shop["worse"] as? [String] == ["failure rate 1% → 10%", "p95 100 → 300 ms", "errors 2 → 12"], "\(shop)")
    #expect((shop["previous"] as? [String: Any])?["p95_ms"] as? Double == 100)
    #expect(services[1]["worse"] as? [String] == ["no requests, 50 before"])
    #expect(services[1]["avg_ms"] == nil && services[2]["worse"] == nil)
    #expect((answer["previous_period"] as? [String: Any])?["since"] as? String == "2026-12-17T08:00:00Z")

    // The search covers both periods, and its buckets tell them apart; the end of the one before isn't in it.
    let body = stub.body(0)
    let range = try #require(timestamps(body))
    #expect(range.gte == milliseconds("2026-12-17T08:00:00Z") && range.lte == milliseconds("2026-12-17T10:00:00Z"))
    let periods = "\(body)"
    #expect(periods.contains("\(milliseconds("2026-12-17T09:00:00Z"))") && periods.contains("lt =") && periods.contains("case_insensitive"), "\(periods)")

    let cut = object(await tools.call("apm_status", ["limit": 1]))
    #expect((cut["services"] as? [Any])?.count == 1 && (cut["note"] as? String)?.contains("2 quieter services") == true, "\(cut)")
    #expect(text(await tools.call("apm_status", ["since": "2026-12-17T10:00:00Z", "until": "2026-12-17T09:00:00Z"])).contains("The period is empty"))
}

@Test func elasticSlowFindsSlowOperationsAndQueries() async throws {
    func group(_ name: String, count: Int, average: Double, p95: Double, longest: Double, failures: Int = 0, sample: [String: Any]) -> [String: Any] {
        ["key": name, "doc_count": count, "average": ["value": average], "percentiles": ["values": ["95.0": p95]], "longest": ["value": longest],
         "total": ["value": average * Double(count)], "failures": ["doc_count": failures], "services": ["buckets": [["key": "shop"]]],
         "slowest": ["hits": ["hits": [["_source": sample]]]]]
    }
    let stub = Stub([elasticPath: (200, ["aggregations": [
        "transactions": ["groups": ["buckets": [
            group("POST /order", count: 10, average: 120_000, p95: 150_000, longest: 200_000, failures: 2, sample: ["trace": ["id": "t-order"]]),
            group("GET /cart", count: 50, average: 80_000, p95: 200_000, longest: 900_000, sample: ["trace": ["id": "t-cart"], "transaction": ["type": "request"]]),
        ]]],
        "spans": ["groups": ["buckets": [
            group("SELECT FROM carts", count: 30, average: 60_000, p95: 150_000, longest: 800_000,
                  sample: ["trace": ["id": "t-cart"], "span": ["type": "db", "subtype": "postgresql", "db": ["statement": "SELECT * FROM carts WHERE id = $1"],
                                                            "destination": ["service": ["resource": "postgresql"]]], "transaction": ["name": "GET /cart"]]),
        ]]],
    ]])])
    let tools = APMTools(backend: .elastic, url: "https://es:9200", fetch: stub.fetch)
    let answer = object(await tools.call("apm_slow", hour.merging(["service": "shop", "min_duration_ms": 100, "limit": 1]) { $1 }))
    let transactions = try #require(answer["transactions"] as? [[String: Any]], "\(answer)")
    // By p95, not by the average Elasticsearch ordered them by.
    #expect(transactions.count == 1 && transactions[0]["name"] as? String == "GET /cart" && transactions[0]["slowest_trace_id"] as? String == "t-cart", "\(answer)")
    #expect(transactions[0]["p95_ms"] as? Double == 200 && transactions[0]["max_ms"] as? Double == 900 && transactions[0]["service"] as? String == "shop")
    #expect((answer["note"] as? String)?.contains("1 more transactions") == true)
    let query = try #require((answer["spans"] as? [[String: Any]])?.first, "\(answer)")
    #expect(query["statement"] as? String == "SELECT * FROM carts WHERE id = $1" && query["type"] as? String == "db/postgresql" && query["total_ms"] as? Double == 1800, "\(query)")
    #expect(query["destination"] as? String == "postgresql" && query["in"] as? String == "GET /cart")
    let body = "\(stub.body(0))"
    #expect(body.contains("transaction.duration.us") && body.contains("span.duration.us") && body.contains("100000"), "\(body)")
    #expect(timestamps(stub.body(0))?.gte == milliseconds("2026-12-17T09:00:00Z"))

    let spans = object(await tools.call("apm_slow", ["kind": "spans", "span_type": "db"]))
    #expect(spans["transactions"] == nil && spans["spans"] != nil)
    let asked = stub.body(1)
    #expect((asked["aggs"] as? [String: Any])?.keys.sorted() == ["spans"] && "\(asked)".contains("span.type"), "\(asked)")
    #expect(text(await tools.call("apm_slow", ["kind": "queries"])).contains("kind is"))
}

@Test func elasticTimelineBucketsAPeriod() async throws {
    var answer = measures(13, failures: 1, average: 25_000, p95: 60_000, errors: 3)
    answer["timeline"] = ["buckets": [
        measures(10, failures: 1, average: 20_000, p95: 50_000, errors: 1).merging(["key": milliseconds("2026-12-17T09:00:00Z")]) { $1 },
        measures(0).merging(["key": milliseconds("2026-12-17T09:01:00Z")]) { $1 },
    ]]
    let stub = Stub([elasticPath: (200, ["aggregations": answer])])
    let tools = APMTools(backend: .elastic, url: "https://es:9200", fetch: stub.fetch)
    let timeline = object(await tools.call("apm_timeline", hour.merging(["service": "shop", "operation": "GET /cart"]) { $1 }))
    #expect(timeline["interval"] as? String == "1m" && timeline["columns"] as? [String] == ["at", "requests", "failures", "errors", "avg_ms", "p95_ms"], "\(timeline)")
    let rows = try #require(timeline["rows"] as? [[Any]])
    #expect(rows.count == 2 && rows[0][0] as? String == "2026-12-17T09:00:00Z" && rows[0][1] as? Int == 10 && rows[0][4] as? Double == 20 && rows[0][5] as? Double == 50, "\(rows)")
    #expect(rows[1][1] as? Int == 0 && rows[1][4] is NSNull)
    let total = try #require(timeline["total"] as? [String: Any])
    #expect(total["requests"] as? Int == 13 && total["errors"] as? Int == 3 && total["p95_ms"] as? Double == 60, "\(total)")
    let body = stub.body(0)
    let histogram = (((body["aggs"] as? [String: Any])?["timeline"] as? [String: Any])?["date_histogram"] as? [String: Any]) ?? [:]
    #expect(histogram["fixed_interval"] as? String == "60s", "\(body)")
    #expect(((histogram["extended_bounds"] as? [String: Any])?["min"] as? NSNumber)?.int64Value == milliseconds("2026-12-17T09:00:00Z"))
    #expect("\(body)".contains("transaction.name") && "\(body)".contains("GET /cart"))

    _ = await tools.call("apm_timeline", ["since": "1d", "interval": "1h"])
    #expect(((((stub.body(1)["aggs"] as? [String: Any])?["timeline"] as? [String: Any])?["date_histogram"] as? [String: Any])?["fixed_interval"] as? String) == "3600s")
    #expect(text(await tools.call("apm_timeline", ["since": "1d", "interval": "1m"])).contains("1440 buckets"))
}

@Test func elasticErrorsArePeriodsGroups() async throws {
    let sample: [String: Any] = ["@timestamp": "2026-12-17T09:50:00Z", "service": ["name": "shop"], "trace": ["id": "t9"],
                                 "error": ["culprit": "Cart.load", "exception": [["type": "Timeout", "message": "carts timed out"]]]]
    let stub = Stub([elasticPath: (200, ["aggregations": ["groups": ["sum_other_doc_count": 7, "buckets": [
        ["key": "g1", "doc_count": 4, "first": ["value_as_string": "2026-12-17T09:05:00.000Z"], "last": ["value_as_string": "2026-12-17T09:50:00.000Z"],
         "sample": ["hits": ["hits": [["_source": sample]]]]],
    ]]]])])
    let tools = APMTools(backend: .elastic, url: "https://es:9200", fetch: stub.fetch)
    let answer = object(await tools.call("apm_errors", hour))
    let error = try #require((answer["errors"] as? [[String: Any]])?.first, "\(answer)")
    #expect(error["message"] as? String == "Timeout: carts timed out" && error["culprit"] as? String == "Cart.load" && error["trace_id"] as? String == "t9")
    #expect(error["first_seen"] as? String == "2026-12-17T09:05:00.000Z" && error["count"] as? Int == 4)
    #expect((answer["note"] as? String)?.hasPrefix("7 more errors") == true && (answer["period"] as? [String: Any])?["until"] as? String == "2026-12-17T10:00:00Z")
    let range = try #require(timestamps(stub.body(0)))
    #expect(range.gte == milliseconds("2026-12-17T09:00:00Z") && range.lte == milliseconds("2026-12-17T10:00:00Z"))
}

/// A request to shop at `start`: its handler, a query it runs, and a call to billing.
private func shopTrace(_ id: String, at start: String, ms: Int, failed: Bool = false) -> [String: Any] {
    let us = milliseconds(start) * 1000
    return [
        "traceID": id,
        "processes": ["p1": ["serviceName": "shop"], "p2": ["serviceName": "billing"]],
        "spans": [
            ["spanID": id + "a", "operationName": "GET /cart", "processID": "p1", "startTime": us, "duration": ms * 1000, "references": [],
             "tags": failed ? [["key": "error", "value": true]] : []],
            ["spanID": id + "b", "operationName": "SELECT carts", "processID": "p1", "startTime": us + 1000, "duration": 5000,
             "references": [["refType": "CHILD_OF", "spanID": id + "a"]], "tags": [["key": "db.statement", "value": "SELECT * FROM carts"]]],
            ["spanID": id + "c", "operationName": "charge", "processID": "p2", "startTime": us + 2000, "duration": 3000,
             "references": [["refType": "CHILD_OF", "spanID": id + "a"]], "tags": []],
        ] as [[String: Any]],
    ]
}

@Test func jaegerStatusSlowAndTimelineCountASample() async throws {
    let traces = [shopTrace("x1", at: "2026-12-17T09:10:00Z", ms: 100), shopTrace("x2", at: "2026-12-17T09:12:00Z", ms: 200, failed: true),
                  shopTrace("x3", at: "2026-12-17T09:31:00Z", ms: 300)]
    let stub = Stub([
        "/api/services": (200, ["data": ["shop", "billing", "jaeger-all-in-one"]]),
        "/api/traces": (200, ["data": traces]),
    ])
    let tools = APMTools(backend: .jaeger, url: "http://jaeger:16686", fetch: stub.fetch)
    func asked(_ index: Int) -> [String: String] {
        let url = stub.lock.withLock { stub.requests[index].url }
        return Dictionary(uniqueKeysWithValues: (url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []).map { ($0.name, $0.value ?? "") })
    }

    // The stub gives the same traces for the period before: none of them is in it.
    let status = object(await tools.call("apm_status", hour.merging(["service": "shop"]) { $1 }))
    let shop = try #require((status["services"] as? [[String: Any]])?.first, "\(status)")
    #expect(shop["requests"] as? Int == 3 && shop["failure_rate_pct"] as? Double == 33.3 && shop["errors"] as? Int == 1, "\(shop)")
    #expect(shop["avg_ms"] as? Double == 200 && shop["p95_ms"] as? Double == 300 && shop["per_minute"] as? Double == 0.05 && shop["previous"] == nil, "\(shop)")
    #expect((status["sample"] as? String)?.contains("Jaeger keeps no metrics") == true)
    let written = text(await tools.call("apm_status", hour.merging(["service": "shop"]) { $1 }))
    #expect(written.contains("\"per_minute\":0.05,"), "\(written)")
    let periods = [asked(0), asked(1)].map { Int64($0["start"] ?? "") ?? 0 }.sorted()
    #expect(periods == [milliseconds("2026-12-17T08:00:00Z") * 1000, milliseconds("2026-12-17T09:00:00Z") * 1000], "\(periods)")

    let all = object(await tools.call("apm_status", hour.merging(["limit": 1]) { $1 }))
    #expect((all["services"] as? [[String: Any]])?.map { $0["service"] as? String } == ["billing"] && (all["note"] as? String)?.hasPrefix("1 more services") == true, "\(all)")

    let slow = object(await tools.call("apm_slow", hour.merging(["service": "shop"]) { $1 }))
    let operation = try #require((slow["transactions"] as? [[String: Any]])?.first, "\(slow)")
    #expect(operation["name"] as? String == "GET /cart" && operation["count"] as? Int == 3 && operation["max_ms"] as? Double == 300 && operation["slowest_trace_id"] as? String == "x3")
    let spans = try #require(slow["spans"] as? [[String: Any]])
    #expect(spans.map { $0["name"] as? String } == ["SELECT carts", "charge"] && spans[0]["detail"] as? String == "SELECT * FROM carts", "\(spans)")
    let slower = object(await tools.call("apm_slow", hour.merging(["service": "shop", "min_duration_ms": 150, "kind": "transactions"]) { $1 }))
    #expect((slower["transactions"] as? [[String: Any]])?.first?["count"] as? Int == 2 && slower["spans"] == nil, "\(slower)")
    #expect(asked(stub.lock.withLock { stub.requests.count } - 1)["minDuration"] == "150ms")

    let timeline = object(await tools.call("apm_timeline", hour.merging(["service": "shop", "interval": "10m"]) { $1 }))
    let rows = try #require(timeline["rows"] as? [[Any]], "\(timeline)")
    #expect(rows.map { $0[1] as? Int } == [0, 2, 0, 1, 0, 0] && rows[1][2] as? Int == 1 && rows[3][0] as? String == "2026-12-17T09:30:00Z", "\(rows)")
    #expect((timeline["total"] as? [String: Any])?["requests"] as? Int == 3)
    #expect(text(await tools.call("apm_timeline", hour)).contains("Give service"))
}
