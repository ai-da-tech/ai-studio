import Foundation
import MCP

/// A separate endpoint and credential for each service. Only fixed GET routes are exposed.
struct MonitoringTools: Sendable {
    let kind: String
    let client: TrackerREST
    let organization: String
    typealias Args = TrackerREST.Arguments

    init(kind: String, environment: [String: String]) throws {
        self.kind = kind
        let prefix = kind.uppercased()
        organization = environment["SENTRY_ORGANIZATION"] ?? ""
        if kind == "sentry" {
            guard !organization.isEmpty, organization.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else {
                throw KafkaTools.Problem("Set SENTRY_ORGANIZATION to the organization slug.")
            }
        }
        let token = environment[prefix + "_TOKEN"] ?? ""
        let server = environment[prefix + "_URL"] ?? ""
        guard let url = URL(string: server), let host = url.host, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && (token.isEmpty || ["localhost", "127.0.0.1", "[::1]"].contains(host))) else {
            throw KafkaTools.Problem("Set \(prefix)_URL to a service URL. Use HTTPS for remote tokens.")
        }
        client = try TrackerREST(name: kind, server: server, path: "", headers: token.isEmpty ? [:] : ["Authorization": "Bearer " + token])
    }

    var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        let query = TrackerREST.string("Search expression")
        let limit = TrackerREST.integer("Maximum results, 1 to 100")
        switch kind {
        case "prometheus":
            return [
                Tool(name: "prometheus_query", description: "Evaluate a PromQL instant query.", inputSchema: KafkaTools.schema(["query": query, "limit": limit], required: ["query"]), annotations: read),
                Tool(name: "prometheus_alerts", description: "Read active Prometheus alerts.", inputSchema: KafkaTools.schema([:]), annotations: read)
            ]
        case "grafana":
            return [Tool(name: "grafana_dashboards", description: "Find dashboards by title and tag.", inputSchema: KafkaTools.schema(["query": query, "tag": TrackerREST.string("Dashboard tag"), "limit": limit]), annotations: read)]
        case "sentry":
            return [Tool(name: "sentry_issues", description: "Find grouped issues in the configured organization, unresolved by default.", inputSchema: KafkaTools.schema(["query": query, "limit": limit]), annotations: read)]
        default: return []
        }
    }

    func route(_ name: String, args: Args) throws -> (String, [String: String]) {
        guard tools.contains(where: { $0.name == name }) else { throw KafkaTools.Problem("Unknown tool.") }
        let limit = String(args.limit())
        switch name {
        case "prometheus_query": return ("/api/v1/query", ["query": try args.required("query"), "timeout": "15s", "limit": limit])
        case "prometheus_alerts": return ("/api/v1/alerts", [:])
        case "grafana_dashboards":
            var query = ["type": "dash-db", "limit": limit]
            query["query"] = args.text("query")
            query["tag"] = args.text("tag")
            return ("/api/search", query)
        case "sentry_issues": return ("/api/0/organizations/\(organization)/issues/", ["query": args.text("query") ?? "is:unresolved", "per_page": limit])
        default: throw KafkaTools.Problem("Unknown tool.")
        }
    }

    func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        await TrackerREST.result {
            let (path, query) = try route(name, args: Args(values: arguments))
            return try await client.json("GET", path, query: query)
        }
    }
}
