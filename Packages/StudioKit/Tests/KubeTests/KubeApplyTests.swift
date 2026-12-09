import Foundation
import Testing
@testable import Kube

@Test func manifestsAreSplitAndNamed() throws {
    let text = """
    # the app
    ---
    apiVersion: apps/v1
    kind: Deployment
    metadata:
      labels:
        name: not-this
      name: "web"   # the app
      namespace: shop
    spec:
      template:
        metadata:
          name: nor-this
    --- # the service
    apiVersion: v1
    kind: Service
    metadata: {name: web, namespace: blog}
    ---
    apiVersion: v1
    kind: Namespace
    metadata:
      name: 'my-namespace'
    ...
    """
    let manifest = try KubeManifest(text)
    #expect(manifest.documents.map(\.title) == ["Deployment web (shop)", "Service web (blog)", "Namespace my-namespace"])
    #expect(manifest.documents[0].text.hasPrefix("apiVersion: apps/v1\n"))
    #expect(throws: KubeManifest.Problem.empty) { try KubeManifest("# nothing\n---\n") }
    #expect(throws: KubeManifest.Problem.unnamed(2)) { try KubeManifest("apiVersion: v1\nkind: A\nmetadata:\n  name: a\n---\nkind: B\n") }
    #expect(throws: KubeManifest.Problem.list) { try KubeManifest("apiVersion: v1\nkind: List\nitems: []\n") }
}

@Test func everyTemplateNamesItsObjects() throws {
    #expect(KubeTemplate.all.count == 13)
    for template in KubeTemplate.all {
        let manifest = try KubeManifest(template.text(namespace: "shop"))
        #expect(manifest.documents.allSatisfy { $0.kind == "Namespace" || $0.namespace == "shop" }, "\(template.title)")
    }
}

/// Server-side apply on the test k3s (scripts/test-kubernetes): `STUDIO_K3S_LIVE=1` with it up.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil))
func manifestsApplyOnTheTestCluster() async throws {
    let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
    let config = try await KubeConfig.load(path: path)
    let client = try KubeClient(try #require(config.contexts.first { $0.name == "ai-studio-test" }))
    let name = "apply-\(UUID().uuidString.prefix(6).lowercased())"
    let template = try #require(KubeTemplate.all.first { $0.title == "Deployment + Service" })
    let manifest = try KubeManifest(template.text(namespace: "shop").replacingOccurrences(of: "my-app", with: name))

    let review = try await client.apply(manifest, namespace: "shop", dryRun: true)
    #expect(review.count == 2 && review.allSatisfy { $0.before == nil && $0.after.contains(name) })
    #expect((try? await client.yaml(.deployments, name: name, namespace: "shop")) == nil)

    let applied = try await client.apply(manifest, namespace: "shop", dryRun: false)
    #expect(applied.map(\.namespace) == ["shop", "shop"])
    let scaled = try KubeManifest(manifest.documents[0].text.replacingOccurrences(of: "replicas: 2", with: "replicas: 1"))
    let again = try await client.apply(scaled, namespace: "", dryRun: true)
    #expect(again[0].before?.contains("replicas: 2") == true && again[0].after.contains("replicas: 1"))

    let secret = try KubeManifest("apiVersion: v1\nkind: Secret\nmetadata:\n  name: \(name)\nstringData:\n  password: hunter2\n")
    let masked = try await client.apply(secret, namespace: "shop", dryRun: true)
    #expect(!masked[0].after.contains("hunter2") && !masked[0].after.contains("aHVudGVyMg"))

    await #expect(throws: KubeApplyError.self) {
        try await client.apply(try KubeManifest("apiVersion: v1\nkind: Nonsense\nmetadata:\n  name: a\n"), namespace: "shop", dryRun: true)
    }
    try await client.delete(.deployments, name: name, namespace: "shop")
    try await client.delete(.services, name: name, namespace: "shop")
}
