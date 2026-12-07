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
    #expect(found.contains("\"trace_id\" : \"abc123\"") && found.contains("\"duration_ms\" : 120") && found.contains("\"failed\" : true"), "\(found)")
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
    #expect(errors.contains("CardDeclined: card declined") && errors.contains("\"operation\" : \"charge\""), "\(errors)")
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
    #expect(services.contains("\"avg_ms\" : 12.3") && services.contains("\"failures\" : 3") && services.contains("prod"), "\(services)")
    let asked = stub.body(stub.requests.count - 1)
    #expect("\(asked)".contains("now-6h") && "\(asked)".contains("service.name"))
    #expect(stub.lock.withLock { stub.requests.last?.value(forHTTPHeaderField: "Authorization") } == "ApiKey a2V5")
    #expect(stub.lock.withLock { stub.requests.last?.url?.query()?.contains("ignore_unavailable=true") } == true)

    let traces = text(await tools.call("apm_find_traces", ["errors_only": true, "sort": "slowest", "min_duration_ms": 200]))
    #expect(traces.contains("\"trace_id\" : \"t1\"") && traces.contains("\"duration_ms\" : 250") && traces.contains("HTTP 5xx"), "\(traces)")
    let search = "\(stub.body(stub.requests.count - 1))"
    #expect(search.contains("failure") && search.contains("200000") && search.contains("parent.id"), "\(search)")

    let tree = text(await tools.call("apm_trace", ["trace_id": "t1"]))
    let lines = tree.split(separator: "\n").map(String.init)
    #expect(lines[0] == "2 spans, 250 ms, services: shop, 2 with errors", "\(tree)")
    #expect(lines[1] == "POST /order [shop · request] 250 ms at +0.0 ms ✗ HTTP 5xx", "\(tree)")
    #expect(lines[2] == "  SELECT FROM orders [shop · db/postgresql] 30 ms at +10 ms ✗ PSQLException: deadlock detected", "\(tree)")
    #expect(lines[3].hasSuffix("SELECT * FROM orders"))

    #expect(text(await tools.call("apm_find_traces", ["since": "soon"])).contains("since is"))
}

@Test func apmSettingsAreReadAsGiven() {
    #expect(APMTools.address(" jaeger:16686/ ") == "http://jaeger:16686")
    #expect(APMTools.authorization(apiKey: nil, token: nil, username: "elastic", password: "pw") == "Basic " + Data("elastic:pw".utf8).base64EncodedString())
    #expect(APMTools.authorization(apiKey: "ApiKey x", token: "t", username: nil, password: nil) == "ApiKey x")
    #expect(APMTools.Since("15m")?.seconds == 900 && APMTools.Since("2d")?.dateMath == "now-2d" && APMTools.Since("1y") == nil)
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
