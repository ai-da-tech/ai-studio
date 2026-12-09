import Foundation
import Testing
@testable import Kube

@Test func managedFieldsAreLeftOut() {
    let yaml = """
    apiVersion: v1
    kind: ConfigMap
    metadata:
      creationTimestamp: "2026-12-01T00:00:00Z"
      managedFields:
      - apiVersion: v1
        fieldsType: FieldsV1
        fieldsV1:
          f:data: {}
        manager: kubectl
      - apiVersion: v1
        manager: other
      name: settings
      namespace: web
    data:
      a: "1"
    """
    #expect(KubeYAML.withoutManagedFields(yaml) == """
    apiVersion: v1
    kind: ConfigMap
    metadata:
      creationTimestamp: "2026-12-01T00:00:00Z"
      name: settings
      namespace: web
    data:
      a: "1"
    """)
}

@Test func theDiffShowsChangesWithTheirContext() {
    let old = (1...20).map { "line \($0)" }.joined(separator: "\n")
    var lines = (1...20).map { "line \($0)" }
    lines[9] = "line ten"
    lines.append("line 21")
    let diff = KubeYAML.diff(old, lines.joined(separator: "\n"), context: 2)
    #expect(diff.map(\.kind) == [.gap, .same, .same, .removed, .added, .same, .same, .gap, .same, .same, .added])
    #expect(diff[3].text == "line 10" && diff[3].old == 10 && diff[4].text == "line ten" && diff[4].new == 10)
    #expect(diff.last?.new == 21)
    #expect(KubeYAML.diff(old, old).isEmpty)
}

@Test func aRefusalInYAMLIsRead() {
    let yaml = "apiVersion: v1\nkind: Status\nmessage: 'Operation cannot be fulfilled: the object has been modified; it''s stale'\nreason: Conflict\n"
    #expect(KubeClient.statusMessage(Data(yaml.utf8)) == "Operation cannot be fulfilled: the object has been modified; it's stale")
    #expect(KubeClient.statusMessage(Data(#"{"kind":"Status","message":"forbidden"}"#.utf8)) == "forbidden")
}

@Test func aSecretsValuesAreDots() {
    let yaml = "apiVersion: v1\ndata:\n  password: c2VjcmV0\n  user: YWRtaW4=\nkind: Secret\nmetadata:\n  name: db\ntype: Opaque"
    #expect(KubeYAML.maskingSecretValues(yaml) == "apiVersion: v1\ndata:\n  password: •••\n  user: •••\nkind: Secret\nmetadata:\n  name: db\ntype: Opaque")
}

/// An edit checked, applied, refused when stale, and an object deleted, on the throwaway k3s of
/// scripts/test-kubernetes: `STUDIO_K3S_LIVE=1` with it up.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil))
func yamlEditsAndDeletesOnTheTestCluster() async throws {
    let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
    let config = try await KubeConfig.load(path: path)
    let context = try #require(config.contexts.first { $0.name == "ai-studio-test" })
    let client = try KubeClient(context)
    let name = "yaml-\(UUID().uuidString.prefix(6).lowercased())"
    _ = try await client.change("POST", KubeKind.configMaps.path(namespace: "shop"), body: Data("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: \(name)\ndata:\n  mode: test\n".utf8),
                                type: "application/yaml")

    let original = try await client.yaml(.configMaps, name: name, namespace: "shop")
    #expect(original.contains("mode: test") && !original.contains("managedFields"))
    let edited = original.replacingOccurrences(of: "mode: test", with: "mode: live")
    let checked = try await client.replace(.configMaps, name: name, namespace: "shop", yaml: edited, dryRun: true)
    #expect(KubeYAML.diff(original, checked).contains { $0.kind == .added && $0.text.contains("mode: live") })
    #expect(try await client.yaml(.configMaps, name: name, namespace: "shop").contains("mode: test"), "a dry run keeps nothing")

    _ = try await client.replace(.configMaps, name: name, namespace: "shop", yaml: edited, dryRun: false)
    #expect(try await client.yaml(.configMaps, name: name, namespace: "shop").contains("mode: live"))
    // The first YAML's resourceVersion is stale now: the edit made over it is refused, not applied.
    let stale = original.replacingOccurrences(of: "mode: test", with: "mode: stale")
    await #expect(throws: KubeClient.Failure.self) {
        _ = try await client.replace(.configMaps, name: name, namespace: "shop", yaml: stale, dryRun: false)
    }

    try await client.delete(.configMaps, name: name, namespace: "shop", dryRun: true)
    #expect(try await client.yaml(.configMaps, name: name, namespace: "shop").contains("mode: live"))
    try await client.delete(.configMaps, name: name, namespace: "shop")
    await #expect(throws: KubeClient.Failure.self) { _ = try await client.yaml(.configMaps, name: name, namespace: "shop") }
}
