import Foundation
import MCP

/// AI Studio's own APM MCP server's tools, read-only, over whichever backend a project's traces go to: Elastic APM
/// (Elasticsearch's APM data streams, or the older apm-* indices) or Jaeger's HTTP query API, which also holds what
/// OpenTelemetry sends to it. Each backend answers the same tools in the same shape — services, their operations,
/// traces found by service, operation, errors and duration, one trace as a tree of spans, and errors — so an agent
/// asks the same way whatever a project uses.
public struct APMTools: Sendable {
    public enum Backend: String, Sendable, CaseIterable {
        case elastic, jaeger
    }

    /// One HTTP exchange: the request, and the answer's body and status.
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, Int)

    let backend: Backend
    let base: String
    let authorization: String?
    let indices: String
    let fetch: Fetch

    /// `url` is Elasticsearch's (https://host:9200) or Jaeger's query service (http://host:16686, with its base
    /// path if it has one). An `apiKey` is Elasticsearch's encoded key; a `token` is sent as a bearer; a user and
    /// password as basic.
    public init(backend: Backend, url: String, apiKey: String? = nil, token: String? = nil, username: String? = nil, password: String? = nil,
                indices: String? = nil, fetch: Fetch? = nil) {
        self.backend = backend
        base = Self.address(url)
        authorization = Self.authorization(apiKey: apiKey, token: token, username: username, password: password)
        let indices = indices?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.indices = indices.isEmpty ? "traces-apm*,logs-apm.error*,apm-*" : indices
        self.fetch = fetch ?? Self.urlSession
    }

    static func address(_ url: String) -> String {
        var address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty, !address.contains("://") { address = "http://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        return address
    }

    static func authorization(apiKey: String?, token: String?, username: String?, password: String?) -> String? {
        func given(_ value: String?) -> String? {
            let value = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        if let apiKey = given(apiKey) { return apiKey.hasPrefix("ApiKey ") ? apiKey : "ApiKey " + apiKey }
        if let token = given(token) { return token.hasPrefix("Bearer ") ? token : "Bearer " + token }
        if let username = given(username) { return "Basic " + Data("\(username):\(password ?? "")".utf8).base64EncodedString() }
        return nil
    }

    private static let urlSession: Fetch = fetching(trusting: ServerTrust())

    /// Over HTTPS trusting the server's own authority as well as the Mac's; a certificate not trusted is told with
    /// whose it is and how to trust it (`APM_CA_SHA256`).
    public static func fetching(trusting trust: ServerTrust) -> Fetch {
        { request in
            let session = trust.session()
            defer { session.finishTasksAndInvalidate() }
            do {
                let (data, response) = try await ServerTrust.data(for: request, in: session)
                return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            } catch {
                if let why = trust.explain(error, host: request.url?.host() ?? "The server", prefix: "APM") { throw KafkaTools.Problem(why) }
                throw error
            }
        }
    }

    /// Which backend answers at `url`: Jaeger's query service lists services at /api/services, anything else is
    /// taken for Elasticsearch.
    public static func detect(url: String, apiKey: String? = nil, token: String? = nil, username: String? = nil, password: String? = nil,
                              fetch: Fetch? = nil) async -> Backend {
        let probe = APMTools(backend: .jaeger, url: url, apiKey: apiKey, token: token, username: username, password: password, fetch: fetch)
        if let answer = try? await probe.json("GET", "/api/services") as? JSON, answer["data"] != nil { return .jaeger }
        return .elastic
    }

    // MARK: - Tools

    private static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    private static func integer(_ description: String) -> Value { .object(["type": "integer", "description": .string(description)]) }
    private static let since = string("How far back: 15m, 1h, 6h, 2d, 1w. An hour by default; services and errors look back a day.")
    private static let environment = string("Only this environment — production, preproduction, test… as apm_services lists them; every environment when left out. A trace of the wrong environment misleads: give it when the question is about one.")

    public var tools: [Tool] {
        let annotations = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let service = Self.string("The service's name, as apm_services lists it.")
        let serviceNeeded = backend == .jaeger ? ["service"] : []
        return [
            Tool(name: "apm_services", description: "The services that sent traces lately\(backend == .elastic ? ", with their environments, transactions, failures and average duration" : "").",
                 inputSchema: KafkaTools.schema(backend == .elastic ? ["since": Self.since, "environment": Self.environment] : ["since": Self.since]), annotations: annotations),
            Tool(name: "apm_operations", description: "A service's operations — endpoints, handlers, jobs — \(backend == .elastic ? "with how often they ran, their average and 95th percentile duration and failures" : "by name").",
                 inputSchema: KafkaTools.schema(backend == .elastic ? ["service": service, "since": Self.since, "environment": Self.environment] : ["service": service, "since": Self.since],
                                                required: ["service"]), annotations: annotations),
            Tool(name: "apm_find_traces", description: "Traces of a service, newest or slowest first: the trace id, its environment, its operation, when, how long and whether it failed. Then apm_trace shows one.",
                 inputSchema: KafkaTools.schema([
                    "service": service,
                    "environment": Self.environment,
                    "operation": Self.string("Only this operation."),
                    "errors_only": .object(["type": "boolean", "description": "Only traces that failed."]),
                    "min_duration_ms": Self.integer("Only traces at least this long."),
                    "since": Self.since,
                    "sort": .object(["type": "string", "enum": ["recent", "slowest"], "description": "recent by default."]),
                    "limit": Self.integer("Up to 100; 20 by default."),
                 ], required: serviceNeeded), annotations: annotations),
            Tool(name: "apm_trace", description: "One trace as a tree of spans, under the environment it ran in: each span's service, operation, kind, start from the trace's beginning, duration, the database statement or URL it called, and its error.",
                 inputSchema: KafkaTools.schema(["trace_id": Self.string("The trace id.")], required: ["trace_id"]), annotations: annotations),
            Tool(name: "apm_errors", description: "Errors grouped by what they are: the message, type, where they were thrown, the environments they came from, how often, when last, and a trace to open with apm_trace.",
                 inputSchema: KafkaTools.schema([
                    "service": backend == .jaeger ? service : Self.string("Only this service; every service when left out."),
                    "environment": Self.environment,
                    "since": Self.since,
                    "limit": Self.integer("Up to 100; 20 by default."),
                 ], required: serviceNeeded), annotations: annotations),
        ]
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let text = try ToolOutput.text(answer)
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    typealias JSON = [String: Any]

    struct Query {
        var service: String?
        /// Only traces of this environment, as their service says it.
        var environment: String?
        var operation: String?
        var errorsOnly = false
        var minDurationMS: Int?
        var since: Since
        var slowest = false
        var limit = 20
    }

    /// A look back, as Elasticsearch's date math writes it and in seconds for Jaeger.
    struct Since: Equatable {
        let amount: Int
        let unit: Character

        init?(_ text: String) {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let unit = text.last, "smhdw".contains(unit), let amount = Int(text.dropLast()), amount > 0 else { return nil }
            self.amount = amount
            self.unit = unit
        }

        var seconds: Int { amount * ["s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604_800][unit, default: 3600] }
        var dateMath: String { "now-\(amount)\(unit)" }
    }

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        func text(_ key: String) -> String? {
            let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        func integer(_ key: String) -> Int? {
            arguments[key]?.intValue ?? arguments[key]?.doubleValue.map { Int($0) } ?? arguments[key]?.stringValue.flatMap { Int($0) }
        }
        func required(_ key: String) throws -> String {
            guard let value = text(key) else { throw KafkaTools.Problem("Give \(key).") }
            return value
        }
        func since(_ fallback: String) throws -> Since {
            let given = text("since") ?? fallback
            guard let since = Since(given) else { throw KafkaTools.Problem("since is a number and s, m, h, d or w, such as 15m or 2d; not \(given).") }
            return since
        }
        func query(_ fallback: String) throws -> Query {
            Query(service: text("service"), environment: text("environment"), operation: text("operation"), errorsOnly: arguments["errors_only"]?.boolValue == true,
                  minDurationMS: integer("min_duration_ms"), since: try since(fallback), slowest: text("sort") == "slowest",
                  limit: min(100, max(1, integer("limit") ?? 20)))
        }
        guard !base.isEmpty else { throw KafkaTools.Problem("The server has no APM_URL.") }

        switch (name, backend) {
        case ("apm_services", .elastic): return try await elasticServices(try since("1d"), environment: text("environment"))
        case ("apm_services", .jaeger): return try await jaegerServices()
        case ("apm_operations", .elastic): return try await elasticOperations(try required("service"), try since("1d"), environment: text("environment"))
        case ("apm_operations", .jaeger): return try await jaegerOperations(try required("service"))
        case ("apm_find_traces", .elastic): return try await elasticTraces(try query("1h"))
        case ("apm_find_traces", .jaeger):
            _ = try required("service")
            return try await jaegerTraces(try query("1h")).map(\.summary)
        case ("apm_trace", .elastic): return Self.render(try await elasticTrace(try required("trace_id")))
        case ("apm_trace", .jaeger): return Self.render(try await jaegerTrace(try required("trace_id")))
        case ("apm_errors", .elastic): return try await elasticErrors(try query("1d"))
        case ("apm_errors", .jaeger):
            _ = try required("service")
            return try await jaegerErrors(try query("1d"))
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    // MARK: - Spans

    /// A span of either backend, in microseconds.
    struct Span {
        var id: String
        var parent: String?
        var service: String
        var name: String
        var kind: String?
        var start: Double
        var duration: Double
        var error: String?
        var details: [String] = []
        /// The environment its service ran in — production, preproduction, test — when the trace says it.
        var environment: String?
    }

    // MARK: - Environments

    /// Where a service's environment is kept: Elastic APM's own field, then OpenTelemetry's resource attribute in its
    /// current name and its older one — as the APM Server maps it, or as OpenTelemetry sent it.
    static let environmentFields = ["service.environment", "deployment.environment.name", "deployment.environment"]

    /// The environment a document or a set of tags says, by the first of `environmentFields` it has.
    static func environment(_ source: Any?) -> String? {
        for path in environmentFields {
            if let value = string(source, path)?.trimmingCharacters(in: .whitespaces), !value.isEmpty { return value }
        }
        if let resource = field(source, "resource.attributes") { return environment(resource) }
        return nil
    }

    /// The environments spans ran in, each once, in the order first seen.
    static func environments(_ spans: [Span]) -> [String] {
        var seen = Set<String>()
        return spans.compactMap(\.environment).filter { seen.insert($0).inserted }
    }

    /// Whether `environment` is the one asked for, case aside.
    static func matches(_ environment: String?, _ asked: String?) -> Bool {
        guard let asked else { return true }
        return environment?.caseInsensitiveCompare(asked) == .orderedSame
    }

    static func milliseconds(_ microseconds: Double) -> Double { (microseconds / 100).rounded() / 10 }

    static func format(_ microseconds: Double) -> String {
        let ms = microseconds / 1000
        if ms >= 1000 { return String(format: "%.2f s", ms / 1000) }
        if ms >= 10 { return String(format: "%.0f ms", ms) }
        return String(format: "%.1f ms", ms)
    }

    /// The spans as an indented tree, children in the order they started, each with its offset from the trace's start.
    static func render(_ spans: [Span], limit: Int = 500) -> String {
        guard let first = spans.map(\.start).min() else { return "The trace has no spans." }
        let ids = Set(spans.map(\.id))
        var children: [String: [Span]] = [:]
        var roots: [Span] = []
        for span in spans {
            if let parent = span.parent, ids.contains(parent), parent != span.id { children[parent, default: []].append(span) } else { roots.append(span) }
        }
        let end = spans.map { $0.start + $0.duration }.max() ?? first
        let services = Set(spans.map(\.service)).sorted()
        let failed = spans.filter { $0.error != nil }.count
        let environments = environments(spans)
        let environment = environments.isEmpty ? "" : ", environment\(environments.count > 1 ? "s" : ""): \(environments.joined(separator: ", "))"
        var lines = ["\(spans.count) spans, \(format(end - first)), services: \(services.joined(separator: ", "))\(environment)\(failed > 0 ? ", \(failed) with errors" : "")"]
        var shown = 0
        var seen = Set<String>()
        func walk(_ span: Span, _ depth: Int) {
            guard shown < limit, seen.insert(span.id).inserted else { return }
            shown += 1
            // A span's own environment only where the trace crosses environments, which is worth seeing.
            let own = environments.count > 1 ? span.environment.map { " · \($0)" } ?? "" : ""
            var line = String(repeating: "  ", count: depth) + "\(span.name) [\(span.service)\(span.kind.map { " · \($0)" } ?? "")\(own)] \(format(span.duration)) at +\(format(span.start - first))"
            if let error = span.error { line += " ✗ \(error)" }
            lines.append(line)
            for detail in span.details { lines.append(String(repeating: "  ", count: depth + 1) + "  " + detail) }
            for child in (children[span.id] ?? []).sorted(by: { $0.start < $1.start }) { walk(child, depth + 1) }
        }
        for root in roots.sorted(by: { $0.start < $1.start }) { walk(root, 0) }
        if spans.count > shown { lines.append("… \(spans.count - shown) more spans not shown.") }
        return lines.joined(separator: "\n")
    }

    // MARK: - HTTP

    func json(_ method: String, _ path: String, query: [String: String] = [:], body: JSON? = nil) async throws -> Any {
        guard var components = URLComponents(string: base + path) else { throw KafkaTools.Problem("Bad address \(base + path).") }
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw KafkaTools.Problem("Bad address \(base + path).") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, status) = try await fetch(request)
        let object = try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            let name = backend == .elastic ? "Elasticsearch" : "Jaeger"
            let reason = Self.reason(object)
            switch status {
            case 401: throw KafkaTools.Problem("\(name) didn't accept the credentials\(reason.map { ": \($0)" } ?? "").")
            case 403: throw KafkaTools.Problem("\(name) refused\(reason.map { ": \($0)" } ?? ""). The user or key needs to read the APM indices.")
            case 404 where backend == .elastic: throw KafkaTools.Problem("Elasticsearch has no \(path)\(reason.map { ": \($0)" } ?? ""). APM_URL is Elasticsearch's address, not Kibana's.")
            case 404: throw KafkaTools.Problem("Jaeger has no \(path). APM_URL is the query service's address, such as http://host:16686.")
            default: throw KafkaTools.Problem("\(name) answered \(status)\(reason.map { ": \($0)" } ?? "").")
            }
        }
        guard let object else { throw KafkaTools.Problem("The answer to \(path) isn't JSON. Is APM_URL the right address?") }
        return object
    }

    static func reason(_ object: Any?) -> String? {
        guard let object = object as? JSON else { return nil }
        if let error = object["error"] as? JSON { return (error["reason"] ?? error["type"]).map { "\($0)" } }
        if let errors = object["errors"] as? [JSON], let first = errors.first { return (first["msg"] ?? first["message"]).map { "\($0)" } }
        return (object["error"] ?? object["message"]).map { "\($0)" }
    }

    // MARK: - Elastic APM

    /// A field of an Elasticsearch document, whether its source nests objects or keeps the dots in its keys.
    static func field(_ value: Any?, _ path: String) -> Any? {
        guard let object = value as? JSON else {
            if let list = value as? [Any], let first = list.first { return field(first, path) }
            return nil
        }
        if let direct = object[path] { return direct }
        var head = ""
        for part in path.split(separator: ".") {
            head = head.isEmpty ? String(part) : head + "." + part
            if let next = object[head], head.count < path.count {
                if let found = field(next, String(path.dropFirst(head.count + 1))) { return found }
            }
        }
        return nil
    }

    static func string(_ value: Any?, _ path: String) -> String? {
        switch field(value, path) {
        case let text as String: text
        case let number as NSNumber: number.stringValue
        default: nil
        }
    }

    static func number(_ value: Any?, _ path: String) -> Double? {
        switch field(value, path) {
        case let number as NSNumber: number.doubleValue
        case let text as String: Double(text)
        default: nil
        }
    }

    private func search(_ body: JSON) async throws -> JSON {
        let path = "/" + indices.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.joined(separator: ",") + "/_search"
        guard let answer = try await json("POST", path, query: ["ignore_unavailable": "true", "allow_no_indices": "true"], body: body) as? JSON else {
            throw KafkaTools.Problem("Elasticsearch's answer isn't an object.")
        }
        return answer
    }

    private static func hits(_ answer: JSON) -> [JSON] {
        ((answer["hits"] as? JSON)?["hits"] as? [JSON] ?? []).compactMap { $0["_source"] as? JSON }
    }

    private static func buckets(_ answer: JSON, _ name: String) -> [JSON] {
        ((answer["aggregations"] as? JSON)?[name] as? JSON)?["buckets"] as? [JSON] ?? []
    }

    private static func term(_ field: String, _ value: Any) -> JSON { ["term": [field: value]] }
    private static func event(_ kind: String) -> JSON { term("processor.event", kind) }
    private static func range(_ since: Since) -> JSON { ["range": ["@timestamp": ["gte": since.dateMath]]] }
    private static func filter(_ clauses: [JSON]) -> JSON { ["bool": ["filter": clauses]] }

    /// Documents of `environment` in any of the fields it may be kept in, case aside.
    static func environmentClause(_ environment: String) -> JSON {
        ["bool": ["should": environmentFields.map { ["term": [$0: ["value": environment, "case_insensitive": true]]] },
                  "minimum_should_match": 1]]
    }

    private static func average(_ bucket: JSON, _ name: String) -> Any {
        ((bucket[name] as? JSON)?["value"] as? Double).map { milliseconds($0) } ?? NSNull()
    }

    private func elasticServices(_ since: Since, environment: String? = nil) async throws -> [JSON] {
        let answer = try await search([
            "size": 0, "track_total_hits": false,
            "query": Self.filter([Self.event("transaction"), Self.range(since)] + (environment.map { [Self.environmentClause($0)] } ?? [])),
            "aggs": ["services": [
                "terms": ["field": "service.name", "size": 200],
                "aggs": [
                    "failures": ["filter": Self.term("event.outcome", "failure")],
                    "duration": ["avg": ["field": "transaction.duration.us"]],
                    "environment": ["terms": ["field": "service.environment", "size": 10]],
                ],
            ]],
        ])
        return Self.buckets(answer, "services").map { bucket in
            var service: JSON = [
                "name": bucket["key"] ?? "",
                "transactions": bucket["doc_count"] ?? 0,
                "failures": (bucket["failures"] as? JSON)?["doc_count"] ?? 0,
                "avg_ms": Self.average(bucket, "duration"),
            ]
            let environments = Self.keys(bucket, ["environment"])
            if !environments.isEmpty { service["environments"] = environments }
            return service
        }
    }

    /// The keys of a bucket's term aggregations, each once. Only `service.environment` is aggregated on: the APM
    /// Server puts OpenTelemetry's environment there, and an aggregation on a field mapped as text fails the search.
    static func keys(_ bucket: JSON, _ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.flatMap { ((bucket[$0] as? JSON)?["buckets"] as? [JSON] ?? []).compactMap { $0["key"] as? String } }
            .filter { seen.insert($0).inserted }
    }

    private func elasticOperations(_ service: String, _ since: Since, environment: String? = nil) async throws -> [JSON] {
        let answer = try await search([
            "size": 0, "track_total_hits": false,
            "query": Self.filter([Self.event("transaction"), Self.term("service.name", service), Self.range(since)]
                                 + (environment.map { [Self.environmentClause($0)] } ?? [])),
            "aggs": ["operations": [
                "terms": ["field": "transaction.name", "size": 200],
                "aggs": [
                    "failures": ["filter": Self.term("event.outcome", "failure")],
                    "duration": ["avg": ["field": "transaction.duration.us"]],
                    "p95": ["percentiles": ["field": "transaction.duration.us", "percents": [95]]],
                    "type": ["terms": ["field": "transaction.type", "size": 1]],
                ],
            ]],
        ])
        let operations = Self.buckets(answer, "operations")
        if operations.isEmpty {
            throw KafkaTools.Problem("\(service) sent no transactions\(environment.map { " in \($0)" } ?? "") in the last \(since.amount)\(since.unit). apm_services lists the services that did, with their environments.")
        }
        return operations.map { bucket in
            let p95 = ((bucket["p95"] as? JSON)?["values"] as? JSON)?.values.first as? Double
            return [
                "name": bucket["key"] ?? "",
                "type": ((bucket["type"] as? JSON)?["buckets"] as? [JSON])?.first?["key"] ?? NSNull(),
                "count": bucket["doc_count"] ?? 0,
                "failures": (bucket["failures"] as? JSON)?["doc_count"] ?? 0,
                "avg_ms": Self.average(bucket, "duration"),
                "p95_ms": p95.map { Self.milliseconds($0) } ?? NSNull(),
            ] as JSON
        }
    }

    private func elasticTraces(_ query: Query) async throws -> [JSON] {
        var clauses = [Self.event("transaction"), Self.range(query.since)]
        if let service = query.service { clauses.append(Self.term("service.name", service)) }
        if let environment = query.environment { clauses.append(Self.environmentClause(environment)) }
        if let operation = query.operation { clauses.append(Self.term("transaction.name", operation)) }
        if query.errorsOnly { clauses.append(Self.term("event.outcome", "failure")) }
        if let minimum = query.minDurationMS { clauses.append(["range": ["transaction.duration.us": ["gte": minimum * 1000]]]) }
        if query.service == nil { clauses.append(["bool": ["must_not": ["exists": ["field": "parent.id"]]]]) }
        let sort: [Any] = query.slowest ? [["transaction.duration.us": "desc"]] : [["@timestamp": "desc"]]
        let answer = try await search(["size": query.limit, "query": Self.filter(clauses), "sort": sort, "track_total_hits": false])
        return Self.hits(answer).map { source in
            var trace: JSON = [
                "trace_id": Self.string(source, "trace.id") ?? "",
                "service": Self.string(source, "service.name") ?? "",
                "operation": Self.string(source, "transaction.name") ?? "",
                "start": Self.string(source, "@timestamp") ?? "",
                "duration_ms": Self.number(source, "transaction.duration.us").map { Self.milliseconds($0) } ?? NSNull(),
                "failed": Self.string(source, "event.outcome") == "failure",
            ]
            if let environment = Self.environment(source) { trace["environment"] = environment }
            if let result = Self.string(source, "transaction.result") { trace["result"] = result }
            if Self.field(source, "parent.id") != nil { trace["root"] = false }
            return trace
        }
    }

    func elasticTrace(_ id: String) async throws -> [Span] {
        let answer = try await search([
            "size": 2000, "track_total_hits": false,
            "query": Self.filter([Self.term("trace.id", id), ["terms": ["processor.event": ["transaction", "span", "error"]]]]),
            "sort": [["@timestamp": "asc"]],
        ])
        let sources = Self.hits(answer)
        guard !sources.isEmpty else { throw KafkaTools.Problem("There's no trace \(id), or it's older than the indices keep.") }
        var spans: [Span] = []
        var errors: [(parent: String?, message: String, start: Double, service: String, environment: String?)] = []
        for source in sources {
            let start = Self.number(source, "timestamp.us") ?? Self.date(Self.string(source, "@timestamp")).map { $0 * 1_000_000 } ?? 0
            let service = Self.string(source, "service.name") ?? "?"
            let environment = Self.environment(source)
            switch Self.string(source, "processor.event") {
            case "transaction":
                var span = Span(id: Self.string(source, "transaction.id") ?? UUID().uuidString, parent: Self.string(source, "parent.id"), service: service,
                                name: Self.string(source, "transaction.name") ?? "?", kind: Self.string(source, "transaction.type"),
                                start: start, duration: Self.number(source, "transaction.duration.us") ?? 0)
                span.environment = environment
                if Self.string(source, "event.outcome") == "failure" { span.error = Self.string(source, "transaction.result") ?? "failed" }
                if let url = Self.string(source, "url.full") { span.details.append([Self.string(source, "http.request.method"), url].compactMap { $0 }.joined(separator: " ")) }
                spans.append(span)
            case "span":
                let kind = [Self.string(source, "span.type"), Self.string(source, "span.subtype")].compactMap { $0 }.joined(separator: "/")
                var span = Span(id: Self.string(source, "span.id") ?? UUID().uuidString, parent: Self.string(source, "parent.id"), service: service,
                                name: Self.string(source, "span.name") ?? "?", kind: kind.isEmpty ? nil : kind,
                                start: start, duration: Self.number(source, "span.duration.us") ?? 0)
                span.environment = environment
                if Self.string(source, "event.outcome") == "failure" { span.error = "failed" }
                if let statement = Self.string(source, "span.db.statement") { span.details.append(Self.clip(statement)) }
                if let url = Self.string(source, "url.original") ?? Self.string(source, "span.http.url.original") {
                    let status = Self.string(source, "http.response.status_code") ?? Self.string(source, "span.http.response.status_code")
                    span.details.append(url + (status.map { " → \($0)" } ?? ""))
                }
                spans.append(span)
            case "error":
                let message = Self.errorMessage(source)
                errors.append((Self.string(source, "parent.id"), message, start, service, environment))
            default:
                break
            }
        }
        for error in errors {
            if let parent = error.parent, let index = spans.firstIndex(where: { $0.id == parent }) {
                spans[index].error = spans[index].error.map { $0 == "failed" || $0.hasPrefix("HTTP") ? error.message : $0 + "; " + error.message } ?? error.message
            } else {
                spans.append(Span(id: UUID().uuidString, parent: error.parent, service: error.service, name: "error", kind: nil, start: error.start, duration: 0,
                                  error: error.message, environment: error.environment))
            }
        }
        return spans
    }

    static func errorMessage(_ source: JSON) -> String {
        let type = string(source, "error.exception.type")
        let message = string(source, "error.exception.message") ?? string(source, "error.log.message") ?? "error"
        return clip(type.map { "\($0): \(message)" } ?? message)
    }

    static func clip(_ text: String, _ length: Int = 300) -> String {
        let text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return text.count > length ? String(text.prefix(length)) + "…" : text
    }

    static func date(_ text: String?) -> Double? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date.timeIntervalSince1970 }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)?.timeIntervalSince1970
    }

    private func elasticErrors(_ query: Query) async throws -> [JSON] {
        var clauses = [Self.event("error"), Self.range(query.since)]
        if let service = query.service { clauses.append(Self.term("service.name", service)) }
        if let environment = query.environment { clauses.append(Self.environmentClause(environment)) }
        let answer = try await search([
            "size": 0, "track_total_hits": false,
            "query": Self.filter(clauses),
            "aggs": ["groups": [
                "terms": ["field": "error.grouping_key", "size": query.limit],
                "aggs": [
                    "last": ["max": ["field": "@timestamp"]],
                    "environment": ["terms": ["field": "service.environment", "size": 10]],
                    "sample": ["top_hits": ["size": 1, "sort": [["@timestamp": "desc"]],
                                            "_source": ["includes": ["@timestamp", "service.name", "service.environment", "deployment.environment", "deployment.environment.name",
                                                                     "resource.attributes", "trace.id", "transaction.name", "error.exception", "error.log", "error.culprit"]]]],
                ],
            ]],
        ])
        return Self.buckets(answer, "groups").map { bucket in
            let sample = (((bucket["sample"] as? JSON)?["hits"] as? JSON)?["hits"] as? [JSON])?.first?["_source"] as? JSON ?? [:]
            var error: JSON = [
                "message": Self.errorMessage(sample),
                "count": bucket["doc_count"] ?? 0,
                "last_seen": (bucket["last"] as? JSON)?["value_as_string"] ?? Self.string(sample, "@timestamp") ?? NSNull(),
                "service": Self.string(sample, "service.name") ?? NSNull(),
            ]
            // Every environment the group came from: the same error in production and in test isn't one problem.
            let environments = Self.keys(bucket, ["environment"])
            if !environments.isEmpty { error["environments"] = environments } else if let environment = Self.environment(sample) { error["environments"] = [environment] }
            if let culprit = Self.string(sample, "error.culprit") { error["culprit"] = culprit }
            if let operation = Self.string(sample, "transaction.name") { error["operation"] = operation }
            if let trace = Self.string(sample, "trace.id") { error["trace_id"] = trace }
            return error
        }
    }

    // MARK: - Jaeger

    private func data(_ path: String, _ query: [String: String] = [:]) async throws -> Any {
        guard let answer = try await json("GET", path, query: query) as? JSON else { throw KafkaTools.Problem("Jaeger's answer to \(path) isn't an object.") }
        if let errors = answer["errors"] as? [JSON], !errors.isEmpty, (answer["data"] as? [Any])?.isEmpty != false {
            throw KafkaTools.Problem("Jaeger: \(Self.reason(answer) ?? "error").")
        }
        return answer["data"] ?? []
    }

    private static func segment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? text
    }

    private func jaegerServices() async throws -> [String] {
        ((try await data("/api/services")) as? [String] ?? []).filter { $0 != "jaeger-all-in-one" && $0 != "jaeger-query" }.sorted()
    }

    private func jaegerOperations(_ service: String) async throws -> [String] {
        let operations = (try await data("/api/services/\(Self.segment(service))/operations")) as? [String] ?? []
        if operations.isEmpty { throw KafkaTools.Problem("Jaeger has no operations of \(service). apm_services lists the services it has.") }
        return operations.sorted()
    }

    /// A Jaeger trace, read into spans.
    struct JaegerTrace {
        let id: String
        let spans: [Span]

        var summary: JSON {
            let root = spans.first { $0.parent == nil } ?? spans.min { $0.start < $1.start }
            let start = spans.map(\.start).min() ?? 0
            let end = spans.map { $0.start + $0.duration }.max() ?? start
            let failed = spans.filter { $0.error != nil }
            var summary: JSON = [
                "trace_id": id,
                "service": root?.service ?? "",
                "operation": root?.name ?? "",
                "start": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: start / 1_000_000)),
                "duration_ms": APMTools.milliseconds(end - start),
                "spans": spans.count,
                "failed": !failed.isEmpty,
            ]
            if let error = failed.first?.error, error != "error" { summary["error"] = error }
            let environments = APMTools.environments(spans)
            if let environment = root?.environment ?? environments.first { summary["environment"] = environment }
            if environments.count > 1 { summary["environments"] = environments }
            return summary
        }
    }

    /// Jaeger's tags, `[{key, value}]`, as a dictionary.
    static func tags(_ list: Any?) -> JSON {
        var tags: JSON = [:]
        for tag in list as? [JSON] ?? [] { if let key = tag["key"] as? String { tags[key] = tag["value"] } }
        return tags
    }

    static func jaeger(_ trace: JSON) -> JaegerTrace {
        let processes = trace["processes"] as? JSON ?? [:]
        let spans = (trace["spans"] as? [JSON] ?? []).map { raw -> Span in
            let tags = Self.tags(raw["tags"])
            let references = raw["references"] as? [JSON] ?? []
            let parent = (references.first { $0["refType"] as? String == "CHILD_OF" } ?? references.first)?["spanID"] as? String
            let process = processes[raw["processID"] as? String ?? ""] as? JSON
            var span = Span(id: raw["spanID"] as? String ?? UUID().uuidString, parent: parent,
                            service: process?["serviceName"] as? String ?? "?", name: raw["operationName"] as? String ?? "?",
                            kind: tags["span.kind"].map { "\($0)" },
                            start: (raw["startTime"] as? NSNumber)?.doubleValue ?? 0, duration: (raw["duration"] as? NSNumber)?.doubleValue ?? 0)
            // OpenTelemetry's resource — the process's tags in Jaeger — says the environment; a span's own tag as well.
            span.environment = Self.environment(Self.tags(process?["tags"])) ?? Self.environment(tags)
            let failed = "\(tags["error"] ?? "")" == "true" || "\(tags["error"] ?? "")" == "1" || tags["otel.status_code"] as? String == "ERROR"
            if failed {
                var message: String?
                for log in raw["logs"] as? [JSON] ?? [] {
                    var fields: JSON = [:]
                    for field in log["fields"] as? [JSON] ?? [] { if let key = field["key"] as? String { fields[key] = field["value"] } }
                    if let text = fields["exception.message"] ?? fields["error.object"] ?? fields["message"] {
                        message = [fields["exception.type"].map { "\($0)" }, "\(text)"].compactMap { $0 }.joined(separator: ": ")
                        break
                    }
                }
                span.error = clip(message ?? (tags["otel.status_description"] ?? tags["http.status_code"] ?? tags["http.response.status_code"]).map { "\($0)" } ?? "error")
            }
            if let statement = tags["db.statement"] ?? tags["db.query.text"] { span.details.append(clip("\(statement)")) }
            if let url = tags["http.url"] ?? tags["url.full"] ?? tags["http.target"] ?? tags["url.path"] {
                let method = (tags["http.method"] ?? tags["http.request.method"]).map { "\($0) " } ?? ""
                let status = (tags["http.status_code"] ?? tags["http.response.status_code"]).map { " → \($0)" } ?? ""
                span.details.append("\(method)\(url)\(status)")
            }
            if let destination = tags["peer.service"] ?? tags["messaging.destination.name"] ?? tags["messaging.destination"] { span.details.append("→ \(destination)") }
            return span
        }
        return JaegerTrace(id: trace["traceID"] as? String ?? "", spans: spans)
    }

    private func jaegerTraces(_ query: Query, errors: Bool = false) async throws -> [JaegerTrace] {
        let end = Int(Date().timeIntervalSince1970 * 1_000_000)
        var parameters = ["service": query.service ?? "", "start": String(end - query.since.seconds * 1_000_000), "end": String(end),
                          "limit": String(query.slowest ? min(1500, query.limit * 10) : query.limit)]
        if let operation = query.operation { parameters["operation"] = operation }
        if let minimum = query.minDurationMS { parameters["minDuration"] = "\(minimum)ms" }
        if query.errorsOnly || errors { parameters["tags"] = #"{"error":"true"}"# }
        // Jaeger finds by one tag's exact key and value, and the environment has three keys: more traces are read and
        // those of other environments left out here.
        if query.environment != nil { parameters["limit"] = String(min(1500, (Int(parameters["limit"] ?? "") ?? query.limit) * 5)) }
        let traces = ((try await data("/api/traces", parameters)) as? [JSON] ?? []).map(Self.jaeger)
            .filter { trace in query.environment == nil || trace.spans.contains { Self.matches($0.environment, query.environment) } }
        let ordered = traces.sorted { first, second in
            func span(_ trace: JaegerTrace) -> (start: Double, length: Double) {
                let start = trace.spans.map(\.start).min() ?? 0
                return (start, (trace.spans.map { $0.start + $0.duration }.max() ?? start) - start)
            }
            return query.slowest ? span(first).length > span(second).length : span(first).start > span(second).start
        }
        return Array(ordered.prefix(errors ? ordered.count : query.limit))
    }

    func jaegerTrace(_ id: String) async throws -> [Span] {
        let traces = (try await data("/api/traces/\(Self.segment(id))")) as? [JSON] ?? []
        guard let trace = traces.first else { throw KafkaTools.Problem("Jaeger has no trace \(id).") }
        return Self.jaeger(trace).spans
    }

    /// Jaeger keeps no errors apart from spans: the failed spans of a service's failed traces, grouped by service,
    /// operation and message.
    private func jaegerErrors(_ query: Query) async throws -> [JSON] {
        var widened = query
        widened.limit = min(500, query.limit * 10)
        var groups: [String: JSON] = [:]
        var order: [String] = []
        for trace in try await jaegerTraces(widened, errors: true) {
            for span in trace.spans where span.error != nil && Self.matches(span.environment, query.environment) {
                let message = span.error ?? "error"
                let key = "\(span.service)\u{1}\(span.name)\u{1}\(message)"
                let seen = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: span.start / 1_000_000))
                if var group = groups[key] {
                    group["count"] = (group["count"] as? Int ?? 0) + 1
                    if let environment = span.environment, !(group["environments"] as? [String] ?? []).contains(environment) {
                        group["environments"] = (group["environments"] as? [String] ?? []) + [environment]
                    }
                    if let last = group["last_seen"] as? String, seen > last { group["last_seen"] = seen; group["trace_id"] = trace.id }
                    groups[key] = group
                } else {
                    order.append(key)
                    var group: JSON = ["message": message, "service": span.service, "operation": span.name, "count": 1, "last_seen": seen, "trace_id": trace.id]
                    if let environment = span.environment { group["environments"] = [environment] }
                    groups[key] = group
                }
            }
        }
        return order.compactMap { groups[$0] }
            .sorted { ($0["count"] as? Int ?? 0) > ($1["count"] as? Int ?? 0) }
            .prefix(query.limit).map { $0 }
    }
}
