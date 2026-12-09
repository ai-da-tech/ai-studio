import Databases
import Foundation
import Testing
@testable import Kube

@Test func storesAreFoundAmongTheServices() throws {
    let services = try #require(JSONNode.parse(#"""
    {"items":[
      {"metadata":{"name":"prometheus","namespace":"linkerd-viz"},"spec":{"ports":[{"port":9090}]}},
      {"metadata":{"name":"vm-stack-prometheus-node-exporter","namespace":"monitoring"},"spec":{"ports":[{"port":9100}]}},
      {"metadata":{"name":"kube-prometheus-stack-prometheus","namespace":"monitoring"},"spec":{"ports":[{"port":9090},{"port":8080}]}},
      {"metadata":{"name":"vmselect-vm-stack","namespace":"monitoring"},"spec":{"ports":[{"port":8481}]}},
      {"metadata":{"name":"web","namespace":"shop"},"spec":{"ports":[{"port":80}]}}]}
    """#))
    let found = KubeMetricsSource.candidates(in: services)
    #expect(found.map(\.service) == ["vmselect-vm-stack", "kube-prometheus-stack-prometheus", "prometheus"])
    #expect(found[0].base == "/api/v1/namespaces/monitoring/services/vmselect-vm-stack:8481/proxy/select/0/prometheus/api/v1")
}

@Test func queriesSelectWhatTheChartIsFor() {
    #expect(KubeMetricsTarget.pod(namespace: "shop", name: "web-1").memoryQuery
            == #"sum(container_memory_working_set_bytes{namespace="shop",pod="web-1",container!="",container!="POD"})"#)
    #expect(KubeMetricsTarget.workload(namespace: "shop", name: "web.v2", kind: "deployments").cpuQuery
            == #"sum(rate(container_cpu_usage_seconds_total{namespace="shop",pod=~"web\\.v2-[a-z0-9]+-[a-z0-9]+",container!="",container!="POD"}[5m]))"#)
    #expect(KubeMetricsTarget.node("k2-worker").cpuQuery.contains(#"node="k2-worker""#))
}

@Test func rangesAreRead() throws {
    let values = try #require(JSONNode.parse(#"[[1796803186,"0.5"],[1796803246,"NaN"],[1796803306.5,"2"]]"#))
    let points = KubeMetricsPoint.points(values)
    #expect(points.map(\.value) == [0.5, 2])
    #expect(points[1].time.timeIntervalSince1970 == 1796803306.5)
}

/// The store of a real test cluster found and a pod's last hour read from it: `STUDIO_KUBE_LIVE` names a test
/// context of this Mac's kubeconfig; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func aTestClustersMetricsAreRead() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == name })
    let client = try KubeClient(context)
    let source = try #require(await client.metricsSource())
    let pods = try await client.get(KubeKind.pods.path(namespace: "monitoring"))
    let pod = try #require(pods["items"]?.items.first?.at("metadata", "name")?.string)
    let cpu = try await client.metrics(KubeMetricsTarget.pod(namespace: "monitoring", name: pod).cpuQuery, from: source)
    let memory = try await client.metrics(KubeMetricsTarget.pod(namespace: "monitoring", name: pod).memoryQuery, from: source)
    print("\(source.title): \(cpu.count) cpu points, \(memory.count) memory points, last \(memory.last?.value ?? 0) bytes")
    #expect(cpu.count > 30 && memory.count > 30)
    let nodes = try await client.get(KubeKind.nodes.path(namespace: nil))
    let node = try #require(nodes["items"]?.items.first?.at("metadata", "name")?.string)
    #expect(try await client.metrics(KubeMetricsTarget.node(node).memoryQuery, from: source).count > 30)
}
