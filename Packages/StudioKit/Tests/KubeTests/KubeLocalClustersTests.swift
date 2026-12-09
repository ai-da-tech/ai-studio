import Foundation
import Testing
import Updates
@testable import Kube

struct KubeLocalClustersTests {
    @Test func namesAndVersionsAreChecked() {
        #expect(KubeLocalClusters.problem(withName: "dev") == nil)
        #expect(KubeLocalClusters.problem(withName: "dev-2") == nil)
        #expect(KubeLocalClusters.problem(withName: "") != nil)
        #expect(KubeLocalClusters.problem(withName: "Dev") != nil)
        #expect(KubeLocalClusters.problem(withName: "-dev") != nil)
        #expect(KubeLocalClusters.problem(withName: "dev_1") != nil)
        #expect(KubeLocalClusters.problem(withName: String(repeating: "a", count: 33)) != nil)
        #expect(KubeLocalClusters.isVersion(""))
        #expect(KubeLocalClusters.isVersion("v1.31.0"))
        #expect(KubeLocalClusters.isVersion("1.31.0"))
        #expect(!KubeLocalClusters.isVersion("1.31"))
        #expect(!KubeLocalClusters.isVersion("latest"))
        #expect(KubeLocalClusters.Engine.kind.context("dev") == "kind-dev")
        #expect(KubeLocalClusters.Engine.k3d.context("dev") == "k3d-dev")
        #expect(KubeLocalClusters.Engine.minikube.context("dev") == "dev")
    }

    @Test func commandLinesAreAsTheExtensionMakesThem() {
        let options = KubeLocalClusters.Options(engine: .kind, name: "dev", workers: 2, version: "1.31.0", ingressPorts: true)
        #expect(KubeLocalClusters.kindConfig(options) == #"""
        kind: Cluster
        apiVersion: kind.x-k8s.io/v1alpha4
        name: dev
        nodes:
        - role: control-plane
          image: kindest/node:v1.31.0
          kubeadmConfigPatches:
          - |
            kind: InitConfiguration
            nodeRegistration:
              kubeletExtraArgs:
                node-labels: "ingress-ready=true"
          extraPortMappings:
          - containerPort: 80
            hostPort: 80
            protocol: TCP
          - containerPort: 443
            hostPort: 443
            protocol: TCP
        - role: worker
          image: kindest/node:v1.31.0
        - role: worker
          image: kindest/node:v1.31.0

        """#)
        #expect(KubeLocalClusters.kindConfig(.init(engine: .kind, name: "one")) == "kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nname: one\nnodes:\n- role: control-plane\n")
        #expect(KubeLocalClusters.k3dCreateArguments(.init(engine: .k3d, name: "dev", workers: 1, version: "v1.31.4", ingressPorts: true)) ==
                ["cluster", "create", "dev", "--agents", "1", "--kubeconfig-update-default=false", "--kubeconfig-switch-context=false", "--wait",
                 "--image", "rancher/k3s:v1.31.4-k3s1", "-p", "80:80@loadbalancer", "-p", "443:443@loadbalancer"])
        #expect(KubeLocalClusters.k3dCreateArguments(.init(engine: .k3d, name: "dev", version: "v1.31.4+k3s2")).contains("rancher/k3s:v1.31.4+k3s2"))
        #expect(KubeLocalClusters.minikubeStartArguments(.init(engine: .minikube, name: "dev", workers: 1, version: "1.31.0", ingressPorts: true)) ==
                ["start", "--profile", "dev", "--driver", "docker", "--nodes", "2", "--kubernetes-version", "v1.31.0", "--addons", "ingress", "--ports", "80:80,443:443"])
        #expect(KubeLocalClusters.deleteArguments(.init(engine: .kind, name: "dev"), kubeconfig: "/k") == ["delete", "cluster", "--name", "dev", "--kubeconfig", "/k"])
    }

    @Test func listsAreRead() {
        #expect(KubeLocalClusters.kindClusters("dev\nci\n") == [.init(engine: .kind, name: "dev"), .init(engine: .kind, name: "ci")])
        #expect(KubeLocalClusters.kindClusters("No kind clusters found.\n").isEmpty)
        let k3d = #"[{"name":"dev","serversRunning":1,"serversCount":1},{"name":"old","serversRunning":0,"serversCount":1}]"#
        #expect(KubeLocalClusters.k3dClusters(k3d) == [.init(engine: .k3d, name: "dev", status: "running"), .init(engine: .k3d, name: "old", status: "stopped")])
        let minikube = #"{"invalid":[],"valid":[{"Name":"minikube","Status":"Running","Config":{}}]}"#
        #expect(KubeLocalClusters.minikubeClusters(minikube) == [.init(engine: .minikube, name: "minikube", status: "running")])
        #expect(KubeLocalClusters.k3dClusters("not json").isEmpty)
    }

    @Test func programsComeFromTheirReleases() {
        let kind = #"{"tag_name":"v0.33.0","assets":[{"name":"kind-darwin-arm64","browser_download_url":"https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-darwin-arm64","digest":"sha256:0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f","size":9965026}]}"#
        let release = KubeLocalClusters.Engine.kind.release.release(in: try! JSONSerialization.jsonObject(with: Data(kind.utf8)))
        #expect(release?.tag == "v0.33.0")
        #expect(release?.sha256 == "0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f")
    }

    @Test func linesLoseTheirColours() {
        #expect(KubeLocalClusters.plain("\u{1B}[32m ✓ Ensuring node image\u{1B}[0m ") == "✓ Ensuring node image")
    }

    @Test func cloudCommandLinesAndListsAreRead() {
        let yc = #"[{"id":"cat1","name":"main","status":"RUNNING","master":{"regional_master":{"region_id":"ru-central1"},"endpoints":{"external_v4_endpoint":"https://1.2.3.4"}}},{"id":"cat2","name":"inner","master":{"zonal_master":{"zone_id":"ru-central1-a"},"endpoints":{}}}]"#
        let clusters = KubeCloudClusters.clusters(.yandex, from: yc)
        #expect(clusters.map(\.name) == ["main", "inner"])
        #expect(clusters.map(\.location) == ["ru-central1", "ru-central1-a"])
        #expect(clusters.map(\.isPublic) == [true, false])
        #expect(KubeCloudClusters.credentialArguments(clusters[1], file: "/k", internalAddress: true).arguments ==
                ["managed-kubernetes", "cluster", "get-credentials", "--id", "cat2", "--internal", "--kubeconfig", "/k", "--force"])

        let eks = KubeCloudClusters.clusters(.amazon, from: #"{"clusters":["api","jobs"]}"#, scope: "eu-central-1")
        #expect(eks.map(\.name) == ["api", "jobs"])
        #expect(KubeCloudClusters.credentialArguments(eks[0], file: "/k").arguments ==
                ["eks", "update-kubeconfig", "--name", "api", "--region", "eu-central-1", "--kubeconfig", "/k", "--alias", "api"])
        #expect(KubeCloudClusters.listArguments(.amazon, scope: " ") == ["eks", "list-clusters", "--output", "json"])

        let gke = KubeCloudClusters.clusters(.google, from: #"[{"name":"web","location":"europe-west1","status":"RUNNING"}]"#)
        let google = KubeCloudClusters.credentialArguments(gke[0], file: "/k", project: "shop")
        #expect(google.arguments == ["container", "clusters", "get-credentials", "web", "--location", "europe-west1", "--project", "shop"])
        #expect(google.environment == ["KUBECONFIG": "/k"])

        let aks = KubeCloudClusters.clusters(.azure, from: #"[{"id":"/s/1","name":"prod","location":"westeurope","resourceGroup":"rg","powerState":{"code":"Running"}}]"#)
        #expect(aks.first?.status == "Running")
        #expect(KubeCloudClusters.credentialArguments(aks[0], file: "/k").arguments ==
                ["aks", "get-credentials", "--name", "prod", "--resource-group", "rg", "--file", "/k", "--overwrite-existing"])
        #expect(KubeCloudClusters.folders(from: #"[{"id":"b1","name":"default"}]"#).map(\.name) == ["default"])
    }
}

/// Real clusters on AI Studio's own Docker Engine (Lima), with k3d and kind fetched into a folder of the test's:
/// made, listed, reached and deleted. `STUDIO_LOCAL_CLUSTERS_LIVE=1` with the engine running; the kubeconfig is a
/// file of the test's, never ~/.kube/config.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["STUDIO_LOCAL_CLUSTERS_LIVE"] == "1"))
struct LocalClustersOnTheMac {
    let docker = URL.homeDirectory.appending(path: ".ai-studio/lima/docker/sock/docker.sock")

    func setting(_ engine: KubeLocalClusters.Engine, in folder: URL) async throws -> KubeLocalClusters.Setting {
        let tool = engine.release
        let copy = ReleaseTool(repository: tool.repository, command: tool.command, folder: folder.appending(path: engine.rawValue), assetName: tool.assetName)
        let installed = try await copy.install(try await copy.latest())
        var setting = KubeLocalClusters.Setting(docker: docker)
        setting.programs[engine] = installed.executable
        return setting
    }

    @Test(arguments: [KubeLocalClusters.Engine.k3d, .kind])
    func aClusterIsMadeReachedAndDeleted(_ engine: KubeLocalClusters.Engine) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "local-clusters-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let setting = try await setting(engine, in: folder)
        let name = "ai-studio-live"
        let target = folder.appending(path: "config")
        let kubeconfig = try await KubeLocalClusters.create(.init(engine: engine, name: name), setting: setting) { _ in }
        _ = try await KubeConfigImport.merge(kubeconfig, into: target)
        #expect(await KubeLocalClusters.list(setting: setting).contains { $0.engine == engine && $0.name == name })

        let (contexts, _) = try await KubeConfig.load(path: target.path(percentEncoded: false))
        let context = try #require(contexts.first { $0.name == engine.context(name) })
        let client = try KubeClient(context)
        let version = try await client.version()
        #expect(version.hasPrefix("v1."))

        try await KubeLocalClusters.delete(.init(engine: engine, name: name), kubeconfig: target, setting: setting)
        #expect(await !KubeLocalClusters.list(setting: setting).contains { $0.engine == engine && $0.name == name })
        let (left, _) = try await KubeConfig.load(path: target.path(percentEncoded: false))
        #expect(!left.contains { $0.name == engine.context(name) })
    }
}
