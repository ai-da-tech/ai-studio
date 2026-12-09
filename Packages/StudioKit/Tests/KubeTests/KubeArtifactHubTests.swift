import Databases
import Foundation
import Testing
@testable import Kube

@Test func chartsAreGivenToHelmAsTheirRepositoryHasThem() throws {
    let repo = try #require(KubeChartPackage(JSONNode.parse(#"{"package_id": "1", "name": "podinfo", "version": "6.7.0", "repository": {"name": "podinfo", "url": "https://stefanprodan.github.io/podinfo", "official": true}}"#)!))
    #expect(repo.chart.reference == "podinfo" && repo.chart.repo == "https://stefanprodan.github.io/podinfo" && repo.official)
    let oci = try #require(KubeChartPackage(JSONNode.parse(#"{"package_id": "2", "name": "app", "repository": {"name": "r", "url": "oci://registry.example/charts/"}}"#)!))
    #expect(oci.chart.reference == "oci://registry.example/charts/app" && oci.chart.repo == nil)
    let arguments = KubeHelmCommand.install(release: "web", namespace: "shop", package: repo, version: "6.7.0", valuesFile: "/v.yaml", dryRun: true)
    #expect(arguments.prefix(6) == ["upgrade", "--install", "web", "podinfo", "--repo", "https://stefanprodan.github.io/podinfo"])
    #expect(arguments.contains("--create-namespace") && arguments.contains("--dry-run=server") && !arguments.contains("--wait"))
    #expect(KubeArtifactHub.isReleaseName("my-redis-1"))
    #expect(!KubeArtifactHub.isReleaseName("My_Redis") && !KubeArtifactHub.isReleaseName("-a") && !KubeArtifactHub.isReleaseName(String(repeating: "a", count: 54)))
}

/// Artifact Hub itself: `STUDIO_ARTIFACTHUB_LIVE=1`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ARTIFACTHUB_LIVE"] != nil))
func artifactHubFindsCharts() async throws {
    let found = try await KubeArtifactHub.search("podinfo")
    let podinfo = try #require(found.first { $0.name == "podinfo" && $0.repository == "podinfo" })
    let versions = try await KubeArtifactHub.versions(of: podinfo)
    #expect(versions.first == podinfo.version && versions.count > 5)
    let values = try await KubeArtifactHub.values(of: podinfo, version: versions[0])
    #expect(values.contains("replicaCount"))
}

/// helm install from Artifact Hub's chart on the test k3s (scripts/test-kubernetes): `STUDIO_K3S_LIVE=1` with it
/// up and the internet reachable.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil && ProcessInfo.processInfo.environment["STUDIO_ARTIFACTHUB_LIVE"] != nil))
func chartsInstallOnTheTestCluster() async throws {
    let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
    let client = try KubeClient(try #require(try await KubeConfig.load(path: path).contexts.first { $0.name == "ai-studio-test" }))
    let podinfo = try #require(try await KubeArtifactHub.search("podinfo").first { $0.name == "podinfo" && $0.repository == "podinfo" })
    let folder = FileManager.default.temporaryDirectory.appending(path: "install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let values = folder.appending(path: "values.yaml")
    try Data("replicaCount: 1\n".utf8).write(to: values)
    let namespace = "apps-\(UUID().uuidString.prefix(4).lowercased())"
    let review = try await KubeHelmCommand.run(KubeHelmCommand.install(release: "podinfo", namespace: namespace, package: podinfo, version: podinfo.version,
                                                                      valuesFile: values.path(percentEncoded: false), dryRun: true),
                                               context: "ai-studio-test", kubeconfig: path)
    #expect(KubeHelmCommand.manifest(ofJSON: review)?.contains("kind: Deployment") == true)
    #expect(try await client.helmReleases(namespace: namespace).isEmpty)
    _ = try await KubeHelmCommand.run(KubeHelmCommand.install(release: "podinfo", namespace: namespace, package: podinfo, version: podinfo.version,
                                                             valuesFile: values.path(percentEncoded: false), dryRun: false),
                                      context: "ai-studio-test", kubeconfig: path)
    let installed = try #require(try await client.helmReleases(namespace: namespace).first)
    #expect(installed.name == "podinfo" && installed.status == "deployed" && installed.chartVersion == podinfo.version)
    _ = try await KubeHelmCommand.run(["uninstall", "podinfo", "--namespace", namespace, "--wait"], context: "ai-studio-test", kubeconfig: path)
    try await client.delete(.namespaces, name: namespace, namespace: nil)
}
