import Foundation
import Testing
@testable import Kube

@Test func versionsAreReadForTheirMinor() {
    #expect(KubeDoctor.minor("v1.33.1+k3s1") == 33)
    #expect(KubeDoctor.minor("1.37.0") == 37)
    #expect(KubeDoctor.minor("v1.30.14-eks-931bdca") == 30)
    #expect(KubeDoctor.minor(nil) == nil)
}

@Test func removedAPIsAreFoundInAManifest() {
    let manifest = "---\n# Source: a/templates/cron.yaml\napiVersion: batch/v1beta1\nkind: CronJob\nmetadata:\n  name: a\n---\napiVersion: apps/v1\nkind: Deployment\n---\napiVersion: flowcontrol.apiserver.k8s.io/v1beta3\nkind: FlowSchema\n"
    let found = KubeRemovedAPIs.found(in: manifest, source: "a", clusterMinor: 30)
    #expect(found.map(\.entry.kind) == ["CronJob", "FlowSchema"])
    #expect(KubeRemovedAPIs.found(in: manifest, source: "a", clusterMinor: 20).map(\.entry.kind) == [])
}

/// A real test cluster checked: `STUDIO_KUBE_LIVE` names a test context of this Mac's kubeconfig; it is only read.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"] != nil))
func aTestClusterIsChecked() async throws {
    let name = ProcessInfo.processInfo.environment["STUDIO_KUBE_LIVE"]!
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == name })
    let checks = await KubeDoctor.run(try KubeClient(context))
    for check in checks { print("\(check.status) · \(check.title): \(check.detail) [\(check.items.count)]") }
    #expect(checks.first?.status == .ok)
    #expect(checks.count >= 12)
}
