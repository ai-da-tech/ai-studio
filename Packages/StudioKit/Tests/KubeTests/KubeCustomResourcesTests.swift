import Databases
import Foundation
import Testing
@testable import Kube

private func node(_ text: String) throws -> JSONNode { try #require(JSONNode.parse(text)) }

@Test func printerColumnPathsReadAsKubectlReadsThem() throws {
    let object = try node(#"""
    {"metadata":{"name":"web","annotations":{"cert-manager.io/issuer":"letsencrypt"}},
     "spec":{"secretName":"web-tls","dnsNames":["a.example","b.example"]},
     "status":{"conditions":[{"type":"Issuing","status":"False"},{"type":"Ready","status":"True","message":"Up to date"}],"replicas":3}}
    """#)
    #expect(KubeJSONPath.value(".spec.secretName", in: object) == "web-tls")
    #expect(KubeJSONPath.value(#".status.conditions[?(@.type=="Ready")].status"#, in: object) == "True")
    #expect(KubeJSONPath.value(".status.conditions[?(@.type=='Ready')].message", in: object) == "Up to date")
    #expect(KubeJSONPath.value(".status.conditions[?(@.type!=\"Ready\")].type", in: object) == "Issuing")
    #expect(KubeJSONPath.value(".spec.dnsNames[*]", in: object) == "a.example,b.example")
    #expect(KubeJSONPath.value(".spec.dnsNames[-1]", in: object) == "b.example")
    #expect(KubeJSONPath.value(".status.replicas", in: object) == "3")
    #expect(KubeJSONPath.value(#".metadata.annotations.cert-manager\.io/issuer"#, in: object) == "letsencrypt")
    #expect(KubeJSONPath.value(".metadata.annotations['cert-manager.io/issuer']", in: object) == "letsencrypt")
    #expect(KubeJSONPath.value(".status.missing", in: object) == nil)
    #expect(KubeJSONPath.value("..name", in: object) == nil)
}

@Test func aDefinitionMakesAKindWithItsColumns() throws {
    let definition = try node(#"""
    {"spec":{"group":"cert-manager.io","scope":"Namespaced","names":{"plural":"certificates","kind":"Certificate"},
     "versions":[{"name":"v1alpha2","served":false,"storage":false},
                 {"name":"v1","served":true,"storage":true,"additionalPrinterColumns":[
                   {"name":"Ready","type":"string","jsonPath":".status.conditions[?(@.type==\"Ready\")].status"},
                   {"name":"Secret","type":"string","jsonPath":".spec.secretName"},
                   {"name":"Issuer","type":"string","jsonPath":".spec.issuerRef.name","priority":1},
                   {"name":"Age","type":"date","jsonPath":".metadata.creationTimestamp"}]}]}}
    """#)
    let kind = try #require(KubeKind.custom(definition))
    #expect(kind.id == "certificates.cert-manager.io" && kind.title == "Certificate" && kind.isCustom && kind.namespaced)
    #expect(kind.path(namespace: "web") == "/apis/cert-manager.io/v1/namespaces/web/certificates")
    #expect(kind.columns.map(\.title) == ["Name", "Namespace", "Ready", "Secret", "Age"])
    let object = try node(#"{"metadata":{"name":"tls","namespace":"web","creationTimestamp":"2026-12-01T00:00:00Z"},"spec":{"secretName":"tls-secret"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}"#)
    let row = try #require(kind.rows([object], now: try Date("2026-12-09T00:00:00Z", strategy: .iso8601)).first)
    #expect(row.cells.map(\.text) == ["tls", "web", "False", "tls-secret", "8d"])
    #expect(row.cells[2].tone == .failure)
}

@Test func goToResourceMatchesEveryWordAndPutsPrefixesFirst() {
    let objects = [
        KubeObjectName(kind: "pods", name: "shop-web-7d9f", namespace: "shop"),
        KubeObjectName(kind: "deployments", name: "web", namespace: "shop"),
        KubeObjectName(kind: "services", name: "web", namespace: "blog"),
        KubeObjectName(kind: "nodes", name: "worker-1", namespace: nil),
    ]
    let title = { (kind: String) in kind.capitalized }
    #expect(KubeSearch.matches(objects, query: "web", title: title).map(\.kind) == ["deployments", "services", "pods"])
    #expect(KubeSearch.matches(objects, query: "web shop", title: title).map(\.kind) == ["deployments", "pods"])
    #expect(KubeSearch.matches(objects, query: "web services", title: title).map(\.namespace) == ["blog"])
    #expect(KubeSearch.matches(objects, query: "  ", title: title).isEmpty)
}

/// Names on a real test cluster, as metadata alone: `STUDIO_KUBE_LIVE` names a test context; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func namesComeAsMetadata() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == name })
    let client = try KubeClient(context)
    let namespaces = try await client.names(.namespaces, namespace: nil)
    #expect(namespaces.contains { $0.name == "kube-system" && $0.namespace == nil })
    let pods = try await client.names(.pods, namespace: "kube-system")
    #expect(!pods.isEmpty && pods.allSatisfy { $0.namespace == "kube-system" })
    let helm = try await client.helmNames(namespace: nil)
    #expect(Set(helm.map(\.id)).count == helm.count)
    print("namespaces \(namespaces.count), kube-system pods \(pods.count), helm releases \(helm.count)")
}
