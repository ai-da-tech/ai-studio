import Foundation
import Testing
@testable import Kube

private func kubeconfig(context: String, cluster: String, user: String, server: String, token: String) -> String {
    """
    apiVersion: v1
    kind: Config
    current-context: \(context)
    clusters:
    - name: \(cluster)
      cluster:
        server: \(server)
    users:
    - name: \(user)
      user:
        token: \(token)
    contexts:
    - name: \(context)
      context:
        cluster: \(cluster)
        user: \(user)
    """
}

@Test func namesTheKubeconfigHasAreRenamedInWhatIsAdded() throws {
    let existing: [String: Any] = ["clusters": [["name": "default"]], "users": [["name": "admin"]], "contexts": [["name": "dev"]]]
    let added: [String: Any] = [
        "current-context": "dev",
        "clusters": [["name": "default", "cluster": ["server": "https://b"]]],
        "users": [["name": "admin", "user": ["token": "t"]], ["name": "other"]],
        "contexts": [["name": "dev", "context": ["cluster": "default", "user": "admin"]], ["name": "stage", "context": ["cluster": "default", "user": "other"]]],
    ]
    let (file, renamed) = try KubeConfigImport.renaming(added, apart: existing)
    #expect(renamed == ["dev": "dev-2"])
    let contexts = file["contexts"] as? [[String: Any]] ?? []
    #expect(contexts.compactMap { $0["name"] as? String } == ["dev-2", "stage"])
    let first = contexts[0]["context"] as? [String: Any]
    #expect(first?["cluster"] as? String == "default-2" && first?["user"] as? String == "admin-2")
    #expect((contexts[1]["context"] as? [String: Any])?["user"] as? String == "other")
    #expect(file["current-context"] as? String == "dev-2")
}

/// A kubeconfig merged into another, both in a scratch folder, without kubectl; the old one is kept, the user of
/// the added context stays its own though both files call it `admin`.
@Test func aKubeconfigIsMergedIntoAnother() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kube-import-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let target = folder.appending(path: "config")
    try kubeconfig(context: "test-a", cluster: "default", user: "admin", server: "https://a.example:6443", token: "aaa")
        .write(to: target, atomically: true, encoding: .utf8)
    let outcome = try await KubeConfigImport.merge(kubeconfig(context: "test-a", cluster: "default", user: "admin", server: "https://b.example:6443", token: "bbb"),
                                                  into: target)
    #expect(outcome.added == ["test-a-2"] && outcome.renamed == ["test-a": "test-a-2"])
    #expect(outcome.backup.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } == true)
    let merged = try await KubeConfig.load(path: target.path(percentEncoded: false))
    #expect(merged.current == "test-a")
    let added = try #require(merged.contexts.first { $0.name == "test-a-2" })
    #expect(added.server.host == "b.example" && added.credentials == .token("bbb"))
    #expect(merged.contexts.first { $0.name == "test-a" }?.credentials == .token("aaa"))
}

@Test func removingContextsTakesTheirClustersAndUsersNobodyElseUses() {
    let file: [String: Any] = [
        "current-context": "a",
        "clusters": [["name": "one"], ["name": "two"]],
        "users": [["name": "u1"], ["name": "u2"]],
        "contexts": [
            ["name": "a", "context": ["cluster": "one", "user": "u1"]],
            ["name": "b", "context": ["cluster": "one", "user": "u2"]],
            ["name": "c", "context": ["cluster": "two", "user": "u2"]],
        ],
    ]
    let (left, removed) = KubeConfigImport.removing(["a", "c", "missing"], from: file)
    #expect(removed == ["a", "c"])
    #expect((left["contexts"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["b"])
    #expect((left["clusters"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["one"])
    #expect((left["users"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["u2"])
    #expect(left["current-context"] as? String == "b")
}
