import Databases
import Foundation

/// A Prometheus-compatible store in the cluster — VictoriaMetrics' vmselect or vmsingle, Prometheus, Thanos — read
/// through the API server's service proxy, as Lens reads it: what the user may GET, nothing installed.
public struct KubeMetricsSource: Sendable, Hashable {
    public let namespace: String
    public let service: String
    public let port: Int
    /// Before `/api/v1/…`: vmselect's `/select/0/prometheus`, nothing for the others.
    public let prefix: String

    public var title: String { "\(namespace)/\(service)" }

    var base: String { "/api/v1/namespaces/\(namespace)/services/\(service):\(port)/proxy\(prefix)/api/v1" }

    /// The services that look like a store, the likeliest first.
    public static func candidates(in services: JSONNode) -> [KubeMetricsSource] {
        var found: [(rank: Int, source: KubeMetricsSource)] = []
        for service in services["items"]?.items ?? [] {
            guard let name = service.at("metadata", "name")?.string, let namespace = service.at("metadata", "namespace")?.string else { continue }
            let ports = (service.at("spec", "ports")?.items ?? []).compactMap { $0["port"]?.int }
            let lower = name.lowercased()
            if ["exporter", "operator", "alertmanager", "pushgateway", "adapter", "blackbox", "webhook", "grafana"].contains(where: lower.contains) { continue }
            if lower.hasPrefix("vmselect"), ports.contains(8481) {
                found.append((0, KubeMetricsSource(namespace: namespace, service: name, port: 8481, prefix: "/select/0/prometheus")))
            } else if lower.hasPrefix("vmsingle"), ports.contains(8429) {
                found.append((1, KubeMetricsSource(namespace: namespace, service: name, port: 8429, prefix: "")))
            } else if lower.contains("thanos") && lower.contains("query"), let port = ports.first(where: { [9090, 10902].contains($0) }) {
                found.append((2, KubeMetricsSource(namespace: namespace, service: name, port: port, prefix: "")))
            } else if lower.contains("prometheus"), ports.contains(9090) {
                // linkerd-viz's Prometheus keeps linkerd's own metrics, rarely the containers'.
                let rank = namespace.hasPrefix("linkerd") ? 5 : name == "prometheus-operated" ? 2 : 3
                found.append((rank, KubeMetricsSource(namespace: namespace, service: name, port: 9090, prefix: "")))
            }
        }
        return found.sorted { ($0.rank, $0.source.title) < ($1.rank, $1.source.title) }.map(\.source)
    }
}

/// What a chart is drawn for: a pod, a workload's pods, or a node; and the PromQL that reads it, from cAdvisor's
/// container metrics, which every store scraping the kubelets has.
public enum KubeMetricsTarget: Sendable, Hashable {
    case pod(namespace: String, name: String)
    /// A Deployment's, StatefulSet's or DaemonSet's pods, by the names their controllers give them.
    case workload(namespace: String, name: String, kind: String)
    case node(String)

    var selector: String {
        switch self {
        case .pod(let namespace, let name):
            return #"namespace="\#(Self.label(namespace))",pod="\#(Self.label(name))",container!="",container!="POD""#
        case .workload(let namespace, let name, let kind):
            let suffix = kind == "deployments" ? "-[a-z0-9]+-[a-z0-9]+" : kind == "statefulsets" ? "-[0-9]+" : "-[a-z0-9]+"
            return #"namespace="\#(Self.label(namespace))",pod=~"\#(Self.label(Self.regex(name)))\#(suffix)",container!="",container!="POD""#
        case .node(let name):
            return #"node="\#(Self.label(name))",container!="",container!="POD""#
        }
    }

    public var cpuQuery: String { "sum(rate(container_cpu_usage_seconds_total{\(selector)}[5m]))" }
    public var memoryQuery: String { "sum(container_memory_working_set_bytes{\(selector)})" }

    static func label(_ text: String) -> String { text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }

    static func regex(_ text: String) -> String {
        text.map { ".+*?^$()[]{}|\\".contains($0) ? "\\\($0)" : String($0) }.joined()
    }
}

public struct KubeMetricsPoint: Sendable, Hashable {
    public let time: Date
    public let value: Double
}

extension KubeClient {
    /// The first store that answers with container metrics; nil when none does.
    public func metricsSource() async -> KubeMetricsSource? {
        guard let services = try? await get("/api/v1/services") else { return nil }
        for source in KubeMetricsSource.candidates(in: services).prefix(5) {
            if let answer = try? await get(source.base + "/query", query: ["query": "count(container_cpu_usage_seconds_total)"]),
               answer["status"]?.string == "success", !(answer.at("data", "result")?.items ?? []).isEmpty {
                return source
            }
        }
        return nil
    }

    /// `query` over the last `span`, a point every `step`.
    public func metrics(_ query: String, from source: KubeMetricsSource, span: TimeInterval = 3600, step: TimeInterval = 60,
                        now: Date = .now) async throws -> [KubeMetricsPoint] {
        let answer = try await get(source.base + "/query_range", query: [
            "query": query, "start": String(Int(now.timeIntervalSince1970 - span)), "end": String(Int(now.timeIntervalSince1970)),
            "step": String(Int(step)),
        ])
        guard answer["status"]?.string == "success" else {
            throw Failure(message: answer["error"]?.string ?? "The metrics store refused the query.", status: nil)
        }
        return KubeMetricsPoint.points(answer.at("data", "result")?.items.first?["values"])
    }
}

extension KubeMetricsPoint {
    /// A range's `[[time, "value"], …]`.
    static func points(_ values: JSONNode?) -> [KubeMetricsPoint] {
        (values?.items ?? []).compactMap { pair in
            let items = pair.items
            guard items.count == 2, let time = items[0].string.flatMap(Double.init), let value = items[1].string.flatMap(Double.init),
                  value.isFinite else { return nil }
            return KubeMetricsPoint(time: Date(timeIntervalSince1970: time), value: value)
        }
    }
}
