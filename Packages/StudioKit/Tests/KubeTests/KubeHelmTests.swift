import Databases
import Foundation
import Testing
@testable import Kube

@Test func helmTimesWithNanosecondsAreRead() throws {
    let date = try #require(KubeHelmRelease.date("2026-12-09T10:53:10.123456789+03:00"))
    #expect(abs(date.timeIntervalSince1970 - 1_796_802_790.123) < 0.01)
}

@Test func valuesAreLaidOverTheChartsAsHelmDoes() throws {
    let defaults = try #require(JSONNode.parse(#"{"replicaCount":1,"image":{"repository":"nginx","tag":""},"service":{"type":"ClusterIP","port":80},"extra":{"a":1}}"#))
    let given = try #require(JSONNode.parse(#"{"replicaCount":3,"image":{"tag":"1.27"},"extra":null}"#))
    #expect(KubeHelmRelease.merge(defaults, given) == JSONNode.parse(#"{"replicaCount":3,"image":{"repository":"nginx","tag":"1.27"},"service":{"type":"ClusterIP","port":80}}"#))
}

@Test func valuesAreWrittenAsYAML() throws {
    let values = try #require(JSONNode.parse(#"{"replicaCount":3,"name":"web","tag":"1.27","on":"yes","empty":"","list":[{"name":"a","port":80},"b"],"none":{},"note":"line one\nline two\n","key: odd":true,"nothing":null}"#))
    let written = KubeYAMLWriter.yaml(values)
    #expect(written == """
    replicaCount: 3
    name: web
    tag: "1.27"
    "on": "yes"
    empty: ""
    list:
    - name: a
      port: 80
    - b
    none: {}
    note: |
      line one
      line two
    "key: odd": true
    nothing: null
    """, "\(written.debugDescription)")
}

/// Every release of a real test cluster decoded, as the Helm page lists them: `STUDIO_KUBE_LIVE` names a test
/// context of this Mac's kubeconfig; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func aTestClustersReleasesAreRead() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == name })
    let client = try KubeClient(context)
    let started = Date.now
    let releases = try await client.helmReleases(namespace: nil)
    print("\(releases.count) releases in \(Date.now.timeIntervalSince(started)) s; statuses \(Set(releases.map(\.status)))")
    #expect(!releases.isEmpty)
    #expect(releases.allSatisfy { !$0.chart.isEmpty && $0.updated != nil && $0.revision > 0 })
}

@Test func storedChartsStayInTheirFolder() throws {
    let chart = KubeHelmStoredChart(chart: JSONNode.parse("""
    {"metadata": {"name": "demo", "version": "0.1.0", "apiVersion": "v2"}, "values": {"replicaCount": 1},
     "templates": [{"name": "templates/a.yaml", "data": "a2luZDogQQ=="}, {"name": "../../evil", "data": "eA=="}, {"name": "/etc/evil", "data": "eA=="}],
     "files": [{"name": "README.md", "data": "aGk="}]}
    """)!)
    #expect(chart.isUsable && chart.name == "demo" && chart.version == "0.1.0")
    let folder = FileManager.default.temporaryDirectory.appending(path: "chart-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let root = try chart.write(into: folder)
    #expect(try String(contentsOf: root.appending(path: "templates/a.yaml"), encoding: .utf8) == "kind: A")
    #expect(try String(contentsOf: root.appending(path: "Chart.yaml"), encoding: .utf8).contains("name: demo"))
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "README.md").path(percentEncoded: false)))
    #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "../evil").standardizedFileURL.path(percentEncoded: false)))
    let withSubcharts = KubeHelmStoredChart(chart: JSONNode.parse(#"{"metadata": {"name": "a", "dependencies": [{"name": "b"}]}, "templates": [{"name": "t", "data": ""}]}"#)!)
    #expect(!withSubcharts.isUsable)
}

/// The tests that change shop-web on the test k3s, one at a time: helm refuses a second operation on a release.
@Suite(.serialized) struct HelmOnTheTestCluster {

    /// The releases and a release's history read from the throwaway k3s's Secrets, as helm lists them, and a rollback
    /// through helm: `STUDIO_K3S_LIVE=1` with scripts/test-kubernetes up and its shop-web release installed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil && KubeHelmCommand.find() != nil))
    func helmReleasesReadFromTheTestCluster() async throws {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
        let context = try #require(try await KubeConfig.load(path: path).contexts.first { $0.name == "ai-studio-test" })
        let client = try KubeClient(context)
        let release = try #require(try await client.helmReleases(namespace: nil).first { $0.name == "shop-web" })
        #expect(release.namespace == "shop" && release.status == "deployed" && release.chart == "demo" && release.chartVersion == "0.1.0")
        #expect(release.appVersion == "1.16.0" && release.updated != nil && release.manifest.contains("kind: Deployment"))
        #expect(release.allValues["replicaCount"] == release.values["replicaCount"])
        #expect(release.allValues.at("image", "repository")?.string == "nginx")
        let history = try await client.helmHistory("shop-web", namespace: "shop")
        #expect(history.count >= 3 && history.first?.revision == release.revision)
        #expect(history.dropFirst().allSatisfy { $0.status == "superseded" })

        let earlier = history[1]
        let said = try await KubeHelmCommand.run(KubeHelmCommand.rollback(release, to: earlier.revision), context: "ai-studio-test", kubeconfig: path)
        #expect(said.contains("Rollback was a success"), "\(said)")
        let after = try #require(try await client.helmReleases(namespace: "shop").first { $0.name == "shop-web" })
        #expect(after.revision == release.revision + 1 && after.values == earlier.values)
        #expect(after.description.contains("Rollback to \(earlier.revision)"))
    }


    /// helm upgrade from the chart a release keeps, on the test k3s (scripts/test-kubernetes, its release shop-web):
    /// `STUDIO_K3S_LIVE=1` with it up.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil))
    func helmUpgradesWithNewValuesOnTheTestCluster() async throws {
        let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
        let config = try await KubeConfig.load(path: path)
        let client = try KubeClient(try #require(config.contexts.first { $0.name == "ai-studio-test" }))
        let release = try #require(try await client.helmReleases(namespace: "shop").first { $0.name == "shop-web" })
        let chart = try #require(try await client.helmStoredChart(release))
        #expect(chart.isUsable)
        let folder = FileManager.default.temporaryDirectory.appending(path: "helm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try chart.write(into: folder)
        let values = folder.appending(path: "values.yaml")
        let replicas = (release.values["replicaCount"]?.int ?? 1) == 1 ? 2 : 1
        try Data("replicaCount: \(replicas)\n".utf8).write(to: values)

        let output = try await KubeHelmCommand.run(KubeHelmCommand.upgrade(release, chart: root.path(percentEncoded: false), version: nil,
                                                                          valuesFile: values.path(percentEncoded: false), dryRun: true),
                                                   context: "ai-studio-test", kubeconfig: path)
        let manifest = try #require(KubeHelmCommand.manifest(ofJSON: output))
        #expect(manifest.contains("replicas: \(replicas)"))
        #expect(try await client.helmReleases(namespace: "shop").first { $0.name == "shop-web" }?.revision == release.revision)

        _ = try await KubeHelmCommand.run(KubeHelmCommand.upgrade(release, chart: root.path(percentEncoded: false), version: nil,
                                                                 valuesFile: values.path(percentEncoded: false), dryRun: false),
                                          context: "ai-studio-test", kubeconfig: path)
        let upgraded = try #require(try await client.helmReleases(namespace: "shop").first { $0.name == "shop-web" })
        #expect(upgraded.revision == release.revision + 1 && upgraded.values["replicaCount"]?.int == replicas)
    }
}
