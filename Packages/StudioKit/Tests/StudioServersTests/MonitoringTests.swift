import Foundation
import Testing
@testable import StudioServers

@Test func monitoringIsReadOnlyAndKeepsItsOwnRoutes() throws {
    let tools = try MonitoringTools(kind: "prometheus", environment: ["PROMETHEUS_URL": "https://example.test"])
    #expect(tools.tools.allSatisfy { $0.annotations.readOnlyHint == true })
    let (path, query) = try tools.route("prometheus_query", args: .init(values: ["query": "up", "limit": 999]))
    #expect(path == "/api/v1/query" && query["limit"] == "100")
    #expect(throws: (any Error).self) { try tools.route("sentry_issues", args: .init(values: [:])) }
    #expect(throws: (any Error).self) {
        try MonitoringTools(kind: "sentry", environment: ["SENTRY_URL": "https://example.test", "SENTRY_ORGANIZATION": "../"])
    }
    #expect(throws: (any Error).self) {
        try MonitoringTools(kind: "grafana", environment: ["GRAFANA_URL": "http://example.test", "GRAFANA_TOKEN": "test"])
    }
    let grafana = try MonitoringTools(kind: "grafana", environment: ["GRAFANA_URL": "https://example.test"])
    let dashboard = try grafana.route("grafana_dashboards", args: .init(values: ["tag": "db"]))
    #expect(dashboard.1["tag"] == "db")
    let sentry = try MonitoringTools(kind: "sentry", environment: ["SENTRY_URL": "https://example.test", "SENTRY_ORGANIZATION": "test"])
    let issues = try sentry.route("sentry_issues", args: .init(values: [:]))
    #expect(issues.0 == "/api/0/organizations/test/issues/")
}

@Test func monitoringPreservesArithmeticAndLiteralEscapes() {
    var components = URLComponents()
    components.setRESTQuery(["query": "a+b & %2B"])
    #expect(components.percentEncodedQuery == "query=a%2Bb%20%26%20%252B")
}
