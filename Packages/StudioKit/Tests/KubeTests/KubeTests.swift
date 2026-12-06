import Databases
import Foundation
import Kube
import Testing

private let kubeconfig = #"""
{"kind":"Config","current-context":"dev",
 "clusters":[{"name":"c-dev","cluster":{"server":"https://10.0.0.1:6443","certificate-authority-data":"LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0tCkFBRUMKLS0tLS1FTkQgQ0VSVElGSUNBVEUtLS0tLQo="}},
             {"name":"c-prod","cluster":{"server":"https://10.0.0.2:6443","insecure-skip-tls-verify":true}}],
 "users":[{"name":"u-dev","user":{"token":"t0k"}},
          {"name":"u-exec","user":{"exec":{"command":"yc","args":["k8s","create-token"],"env":[{"name":"A","value":"1"}],"apiVersion":"client.authentication.k8s.io/v1beta1"}}},
          {"name":"u-cert","user":{"client-certificate-data":"eA==","client-key-data":"eA=="}}],
 "contexts":[{"name":"dev","context":{"cluster":"c-dev","user":"u-dev","namespace":"shop"}},
             {"name":"exec","context":{"cluster":"c-dev","user":"u-exec"}},
             {"name":"cert","context":{"cluster":"c-dev","user":"u-cert"}},
             {"name":"main","context":{"cluster":"c-prod","user":"u-dev"}}]}
"""#

@Test func kubeconfigReadsAsKubectlShowsIt() throws {
    let (contexts, current) = try KubeConfig.parse(Data(kubeconfig.utf8))
    #expect(current == "dev")
    #expect(contexts.map(\.name) == ["dev", "exec", "cert", "main"])
    let dev = contexts[0]
    #expect(dev.server.absoluteString == "https://10.0.0.1:6443" && dev.namespace == "shop")
    #expect(dev.credentials == .token("t0k"))
    #expect(dev.authorities == [Data([0x00, 0x01, 0x02])])
    #expect(contexts[1].credentials == .exec(command: "yc", args: ["k8s", "create-token"], env: ["A": "1"]))
    #expect(contexts[2].credentials == .clientCertificate)
    // Production by its cluster's name, though the context's says nothing.
    #expect(!dev.looksLikeProduction && contexts[3].looksLikeProduction && contexts[3].insecure)
    #expect(throws: KubeClient.Failure.self) { try KubeClient(contexts[3]) }
    #expect(throws: KubeClient.Failure.self) { try KubeClient(contexts[2]) }
}

@Test func podsShowTheirStatusAsKubectlDoes() throws {
    let list = try #require(JSONNode.parse(#"""
    {"items":[
     {"metadata":{"name":"web-1","namespace":"shop","uid":"1","creationTimestamp":"2026-12-06T10:00:00Z"},
      "spec":{"nodeName":"n1","containers":[{},{}]},
      "status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":2,"state":{"running":{}}},
                                                      {"ready":false,"restartCount":5,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
     {"metadata":{"name":"api-1","namespace":"shop","uid":"2","creationTimestamp":"2026-12-04T12:00:00Z"},
      "spec":{"containers":[{}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0,"state":{"running":{}}}]}}]}
    """#))
    let now = try Date("2026-12-06T12:00:00Z", strategy: .iso8601)
    let rows = KubeKind.pods.rows(of: list, now: now)
    #expect(rows.map(\.name) == ["api-1", "web-1"])
    #expect(rows[1].cells == ["web-1", "shop", "1/2", "CrashLoopBackOff", "7", "n1", "2h"])
    #expect(rows[1].tone == .failure)
    #expect(rows[0].cells[3] == "Running" && rows[0].tone == .ok && rows[0].cells.last == "2d")
}

@Test func secretValuesAreNeverKept() throws {
    let list = try #require(JSONNode.parse(#"{"items":[{"metadata":{"name":"db","namespace":"a","managedFields":[{}]},"type":"Opaque","data":{"password":"c2VjcmV0"}}]}"#))
    let row = try #require(KubeKind.secrets.rows(of: list).first)
    #expect(row.cells[2...3] == ["Opaque", "1"])
    #expect(!row.object.json.contains("c2VjcmV0"))
    #expect(row.object.shown().at("metadata", "managedFields") == nil)
}

/// `STUDIO_KUBE_LIVE` names a test context of this Mac's kubeconfig; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func aTestClusterIsRead() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == name })
    let client = try KubeClient(context)
    #expect(try await client.version().hasPrefix("v1."))
    let namespaces = KubeKind.namespaces.rows(of: try await client.get(KubeKind.namespaces.path(namespace: nil)))
    #expect(!namespaces.isEmpty)
    let pods = KubeKind.pods.rows(of: try await client.get(KubeKind.pods.path(namespace: namespaces[0].name)))
    if let pod = pods.first {
        let container = pod.object.at("spec", "containers")?.items.first?["name"]?.string ?? ""
        _ = try await client.text(KubeKind.pods.path(of: pod.name, namespace: pod.namespace) + "/log", query: ["container": container, "tailLines": "5"])
    }
}
