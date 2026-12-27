import Databases
import Foundation
import Testing
@testable import Kube

private func items(_ json: String) -> [JSONNode] { JSONNode.parse(json)!.items }

@Test func aNamespaceHangsTogether() {
    let lists: [String: [JSONNode]] = [
        "deployments": items(#"""
[{"metadata": {"name": "web", "uid": "d1"}, "spec": {"replicas": 2}, "status": {"readyReplicas": 2}},
                                {"metadata": {"name": "api", "uid": "d2"}, "spec": {"replicas": 1}, "status": {"readyReplicas": 0}}]
"""#),
        "replicasets": items(#"""
[{"metadata": {"name": "web-1", "uid": "r1", "ownerReferences": [{"uid": "d1", "controller": true}]}, "spec": {"replicas": 2}, "status": {"replicas": 2, "readyReplicas": 2}},
                                {"metadata": {"name": "web-0", "uid": "r0", "ownerReferences": [{"uid": "d1", "controller": true}]}, "spec": {"replicas": 0}, "status": {"replicas": 0}},
                                {"metadata": {"name": "api-1", "uid": "r2", "ownerReferences": [{"uid": "d2", "controller": true}]}, "spec": {"replicas": 1}, "status": {"replicas": 1}}]
"""#),
        "pods": items(#"""
[{"metadata": {"name": "web-1-a", "uid": "p1", "labels": {"app": "web"}, "ownerReferences": [{"uid": "r1", "controller": true}]},
                          "spec": {"volumes": [{"configMap": {"name": "settings"}}, {"configMap": {"name": "kube-root-ca.crt"}}],
                                   "containers": [{"envFrom": [{"secretRef": {"name": "db"}}]}]}, "status": {"phase": "Running"}},
                         {"metadata": {"name": "api-1-a", "uid": "p2", "labels": {"app": "api"}, "ownerReferences": [{"uid": "r2", "controller": true}]},
                          "spec": {"containers": [{}]}, "status": {"phase": "Pending"}}]
"""#),
        "services": items(#"""
[{"metadata": {"name": "web"}, "spec": {"selector": {"app": "web"}}}, {"metadata": {"name": "api"}, "spec": {"type": "NodePort", "selector": {"app": "api"}}}]
"""#),
        "ingresses": items(#"""
[{"metadata": {"name": "site"}, "spec": {"rules": [{"host": "shop.example", "http": {"paths": [{"backend": {"service": {"name": "web"}}}, {"backend": {"service": {"name": "gone"}}}]}}]}}]
"""#),
    ]
    let topology = KubeTopology.build(namespace: "shop", lists: lists)
    #expect(topology.columns.map { $0.map(\.name) } == [["site"], ["api", "web", "gone"], ["api", "web"], ["api-1", "web-1"],
                                                       ["api-1-a", "web-1-a"], ["settings", "db"]])
    #expect(!topology.nodes.contains { $0.name == "web-0" || $0.name == "kube-root-ca.crt" })
    #expect(topology.nodes.first { $0.name == "gone" }?.tone == .failure)
    #expect(topology.nodes.first { $0.name == "api" && $0.kind == "services" }?.status == "NodePort")
    #expect(topology.nodes.first { $0.id == "deployments/web" }?.status == "2/2")
    let web = topology.connected(to: "deployments/web")
    let focused = topology.focused(on: "deployments/web")
    #expect(Set(focused.nodes.map(\.id)) == web)
    #expect(focused.edges.allSatisfy { web.contains($0.from) && web.contains($0.to) })
    #expect(topology.focused(on: "deleted").nodes == topology.nodes)
    // A ConfigMap lights up who reads it and what leads to them, not the other workloads.
    #expect(topology.connected(to: "configmaps/settings") == ["configmaps/settings", "pods/web-1-a", "replicasets/web-1", "deployments/web", "services/web", "ingresses/site"])
    #expect(web == ["deployments/web", "replicasets/web-1", "pods/web-1-a", "configmaps/settings", "secrets/db", "services/web", "ingresses/site"])
}

/// A real test cluster's namespace: `STUDIO_KUBE_LIVE` names a test context; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func aTestClustersTopologyIsRead() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let client = try KubeClient(try #require(try await KubeConfig.load().contexts.first { $0.name == name }))
    let topology = await client.topology(namespace: "kube-system")
    print(topology.columns.map(\.count), topology.edges.count, topology.truncated ?? 0)
    #expect(!topology.columns[4].isEmpty && !topology.edges.isEmpty)
}

@Test func topologyReadsNextPageAndReportsFailedKinds() async {
    let topology = await KubeClient.readTopology(namespace: "shop") { path, query in
        if path.hasSuffix("/services") { throw KubeClient.Failure(message: "denied", status: 403) }
        if path.hasSuffix("/pods") {
            if query["continue"] == "next" {
                return JSONNode.parse(#"{"items":[{"metadata":{"name":"last","uid":"last"}}]}"#)!
            }
            if query["continue"] != nil { throw CocoaError(.coderReadCorrupt) }
            let pods = (0..<1000).map { #"{"metadata":{"name":"p\#($0)","uid":"\#($0)"}}"# }
            return JSONNode.parse(#"{"metadata":{"continue":"next"},"items":[\#(pods.joined(separator: ","))]}"#)!
        }
        return JSONNode.parse(#"{"items":[]}"#)!
    }
    #expect(topology.truncated == 1001)
    #expect(topology.nodes.count == KubeTopology.podLimit)
    #expect(topology.failures == ["services": "denied"])
}
