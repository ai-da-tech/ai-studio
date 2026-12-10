import Foundation
import Testing
@testable import Kube

/// A kubeconfig as kubectl, yc and k3s write them.
private let written = """
apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: TFMwdA==
    server: https://10.0.0.1:6443   # the API
  name: test
- cluster:
    certificate-authority: ca.crt
    insecure-skip-tls-verify: true
    server: "https://k2.example:443"
  name: other
contexts:
- context:
    cluster: test
    namespace: web
    user: admin
  name: lime-test
current-context: lime-test
kind: Config
preferences: {}
users:
- name: admin
  user:
    token: 'abc''def'
- name: yc
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1beta1
      args:
      - k8s
      - create-token
      - --profile=default
      command: yc
      env: null
      interactiveMode: IfAvailable
      provideClusterInfo: false
"""

@Test func kubeconfigsAreReadWithoutKubectl() throws {
    let file = try KubeConfigFile.parse(written)
    let clusters = file["clusters"] as? [[String: Any]] ?? []
    #expect(clusters.compactMap { $0["name"] as? String } == ["test", "other"])
    let other = clusters[1]["cluster"] as? [String: Any]
    #expect(other?["server"] as? String == "https://k2.example:443" && other?["insecure-skip-tls-verify"] as? Bool == true)
    #expect((clusters[0]["cluster"] as? [String: Any])?["server"] as? String == "https://10.0.0.1:6443")
    let users = file["users"] as? [[String: Any]] ?? []
    #expect((users[0]["user"] as? [String: Any])?["token"] as? String == "abc'def")
    let exec = (users[1]["user"] as? [String: Any])?["exec"] as? [String: Any]
    #expect(exec?["args"] as? [String] == ["k8s", "create-token", "--profile=default"] && exec?["command"] as? String == "yc")
    #expect(file["current-context"] as? String == "lime-test" && (file["preferences"] as? [String: Any])?.isEmpty == true)

    let (contexts, current) = try KubeConfig.parse(JSONSerialization.data(withJSONObject: file))
    #expect(current == "lime-test" && contexts.map(\.name) == ["lime-test"] && contexts[0].namespace == "web")
}

@Test func filesInKubeconfigAreMergedAsKubectlMergesThem() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kubeconfig-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let first = folder.appending(path: "a"), second = folder.appending(path: "b")
    try written.write(to: first, atomically: true, encoding: .utf8)
    try """
    apiVersion: v1
    kind: Config
    current-context: stage
    clusters:
    - name: test
      cluster: {server: "https://ignored"}
    - name: stage
      cluster:
        server: https://stage:6443
    contexts:
    - name: stage
      context:
        cluster: stage
    """.write(to: second, atomically: true, encoding: .utf8)
    let merged = KubeConfigFile.merge(try [first, second].map { try KubeConfigFile.load([$0.path(percentEncoded: false)]) })
    let clusters = merged["clusters"] as? [[String: Any]] ?? []
    // The first file wins `test` and the current context; its relative path is taken from its folder.
    #expect(clusters.compactMap { $0["name"] as? String } == ["test", "other", "stage"])
    #expect((clusters[0]["cluster"] as? [String: Any])?["server"] as? String == "https://10.0.0.1:6443")
    #expect((clusters[1]["cluster"] as? [String: Any])?["certificate-authority"] as? String == folder.appending(path: "ca.crt").path(percentEncoded: false))
    #expect(merged["current-context"] as? String == "lime-test")
    #expect(KubeConfigFile.paths("~/a:/b", environment: [:]) == [NSString("~/a").expandingTildeInPath, "/b"])
    #expect(KubeConfigFile.paths(nil, environment: ["KUBECONFIG": "/x:/y"]) == ["/x", "/y"])
}

@Test func aWrittenKubeconfigReadsBackTheSame() throws {
    let file = try KubeConfigFile.parse(written)
    let yaml = KubeConfigFile.yaml(file)
    #expect(yaml.hasPrefix("apiVersion: v1\nclusters:\n- name: test\n  cluster:\n    certificate-authority-data: TFMwdA==\n"))
    let again = try KubeConfigFile.parse(yaml)
    #expect(NSDictionary(dictionary: again) == NSDictionary(dictionary: file))
    #expect(YAMLWriter.text("true") == "\"true\"" && YAMLWriter.text("a: b") == "\"a: b\"" && YAMLWriter.text("--profile=x") == "\"--profile=x\"")
}

/// The user's own kubeconfig reads as before: `STUDIO_KUBECONFIG_LIVE=1` prints its contexts' names and servers
/// only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBECONFIG_LIVE"] != nil))
func theMacsKubeconfigIsRead() async throws {
    let (contexts, current) = try await KubeConfig.load()
    print("current:", current ?? "-")
    for context in contexts { print(context.name, context.server.host() ?? "", context.namespace ?? "") }
    #expect(!contexts.isEmpty)
}
