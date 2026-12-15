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
    #expect(contexts[2].credentials == .clientCertificate(certificate: Data("x".utf8), key: Data("x".utf8)))
    // Production by its cluster's name, though the context's says nothing.
    #expect(!dev.looksLikeProduction && contexts[3].looksLikeProduction && contexts[3].insecure)
    // Opened as any other: read only until changes are allowed (the user, 2026-12-15: no needless restrictions).
    #expect(throws: Never.self) { try KubeClient(contexts[3]) }
    #expect(throws: KubeClient.Failure.self) { try KubeClient(contexts[2]) }
}

@Test func podsShowTheirStatusAsKubectlDoes() throws {
    let list = try #require(JSONNode.parse(#"""
    {"items":[
     {"metadata":{"name":"web-1","namespace":"shop","uid":"1","creationTimestamp":"2026-12-06T10:00:00Z"},
      "spec":{"nodeName":"n1","containers":[{"name":"a"},{"name":"b"}]},
      "status":{"phase":"Running","containerStatuses":[{"name":"a","ready":true,"restartCount":2,"state":{"running":{}}},
                                                      {"name":"b","ready":false,"restartCount":5,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
     {"metadata":{"name":"api-1","namespace":"shop","uid":"2","creationTimestamp":"2026-12-04T12:00:00Z"},
      "spec":{"containers":[{}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0,"state":{"running":{}}}]}}]}
    """#))
    let now = try Date("2026-12-06T12:00:00Z", strategy: .iso8601)
    let rows = KubeKind.pods.rows(of: list, now: now)
    #expect(rows.map(\.name) == ["api-1", "web-1"])
    // Name, Namespace, Containers, CPU, Memory, Restarts, Controlled By, Node, QoS, Age, Status.
    #expect(rows[1].cells.map(\.text) == ["web-1", "shop", "", "—", "—", "7", "—", "n1", "—", "2h", "CrashLoopBackOff"])
    #expect(rows[1].tone == .failure && rows[1].cells[10].badge && rows[1].cells[5].tone == .warning)
    #expect(rows[1].cells[2].dots.map(\.tone) == [.ok, .failure])
    #expect(rows[1].cells[7].link == KubeLink(kind: "nodes", name: "n1", namespace: nil))
    #expect(rows[0].cells[10].text == "Running" && rows[0].tone == .ok && rows[0].cells[9].text == "2d")
}

@Test func secretValuesAreNeverKept() throws {
    let list = try #require(JSONNode.parse(#"{"items":[{"metadata":{"name":"db","namespace":"a","managedFields":[{}]},"type":"Opaque","data":{"password":"c2VjcmV0"}}]}"#))
    let row = try #require(KubeKind.secrets.rows(of: list).first)
    #expect(row.cells[2...3].map(\.text) == ["Opaque", "password"])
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
    // A cluster without a metrics server answers nil; one with it knows every node.
    if let nodes = await client.usage(.nodes, namespace: nil) {
        #expect(!nodes.isEmpty && nodes.values.allSatisfy { $0.bytes > 0 })
        #expect(await client.usage(.pods, namespace: nil)?.isEmpty == false)
    }
}

/// `STUDIO_KUBE_POD` is `namespace/pod/container/port` of a running pod in the `STUDIO_KUBE_LIVE` context: a
/// command runs in it, and its port is forwarded and asked for once. Nothing in the pod changes.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_POD"] != nil))
func aPodRunsACommandAndForwardsItsPort() async throws {
    let environment = ProcessInfo.processInfo.environment
    let parts = environment["STUDIO_KUBE_POD"]!.split(separator: "/").map(String.init)
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == environment["STUDIO_KUBE_LIVE"] })
    let client = try KubeClient(context)

    let stream = try await client.exec(pod: parts[1], namespace: parts[0], container: parts[2], command: ["sh", "-c", "echo out-$((6*7)); echo err >&2"], tty: false)
    var output = ""
    var outcome = ""
    for try await message in stream.messages {
        switch message.channel {
        case 1, 2: output += String(decoding: message.data, as: UTF8.self)
        case 3: outcome = String(decoding: message.data, as: UTF8.self)
        default: break
        }
    }
    #expect(output.contains("out-42") && output.contains("err"))
    #expect(outcome.contains("Success"))

    let forward = try KubePortForward(client: client, pod: parts[1], namespace: parts[0], remotePort: Int(parts[3])!)
    let port = try await forward.start()
    defer { forward.stop() }
    let (_, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
    #expect((response as? HTTPURLResponse)?.statusCode != nil)
}

/// `STUDIO_KUBE_DEBUG` is `namespace/pod/container` in the `STUDIO_KUBE_LIVE` context: an ephemeral busybox is
/// added beside the container, answers one command and exits. It stays in the pod's spec, ended, until the pod
/// is replaced, as with `kubectl debug`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_DEBUG"] != nil))
func aDebugContainerAnswersBesideThePod() async throws {
    let environment = ProcessInfo.processInfo.environment
    let parts = environment["STUDIO_KUBE_DEBUG"]!.split(separator: "/").map(String.init)
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == environment["STUDIO_KUBE_LIVE"] })
    let client = try KubeClient(context)
    let name = try await client.addDebugContainer(pod: parts[1], namespace: parts[0], target: parts[2], image: "busybox:1.37")
    let stream = try await client.attach(pod: parts[1], namespace: parts[0], container: name)
    try await stream.send(Data("echo debug-$((6*7)); exit\n".utf8))
    var output = ""
    for try await message in stream.messages where message.channel == 1 {
        output += String(decoding: message.data, as: UTF8.self)
    }
    #expect(output.contains("debug-42"))
}

/// Whether something listens on 127.0.0.1 at `port`; a closed port is refused at once.
private func listens(_ port: UInt16) -> Bool {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    defer { close(socket) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } == 0
    }
}

/// A forward's port closes when it's stopped, and when nobody holds the forward any more.
@Test func aForwardLetGoClosesItsPort() async throws {
    let (contexts, _) = try KubeConfig.parse(Data(kubeconfig.utf8))
    let client = try KubeClient(contexts[0])
    let stopped = try KubePortForward(client: client, pod: "web-1", namespace: "shop", remotePort: 8080)
    let first = try await stopped.start()
    #expect(listens(first))
    stopped.stop()
    try await Task.sleep(for: .milliseconds(200))
    #expect(!listens(first))
    var dropped: KubePortForward? = try KubePortForward(client: client, pod: "web-1", namespace: "shop", remotePort: 8080)
    let second = try await dropped!.start()
    #expect(listens(second))
    dropped = nil
    try await Task.sleep(for: .milliseconds(200))
    #expect(!listens(second))
}

/// Against an HTTPS server that wants a client certificate and answers `/version` with JSON:
/// `STUDIO_KUBE_MTLS=https://localhost:8443|folder`, the folder holding `ca.pem`, `client.pem` and `client.key`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_MTLS"] != nil))
func anAPIServerTakesTheClientsCertificate() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["STUDIO_KUBE_MTLS"]).split(separator: "|").map(String.init)
    let (server, folder) = (parts[0], parts[1])
    let config = #"{"clusters":[{"name":"c","cluster":{"server":"\#(server)","certificate-authority":"\#(folder)/ca.pem"}}],"# +
        #""users":[{"name":"u","user":{"client-certificate":"\#(folder)/client.pem","client-key":"\#(folder)/client.key"}}],"# +
        #""contexts":[{"name":"test","context":{"cluster":"c","user":"u"}}]}"#
    let context = try #require(try KubeConfig.parse(Data(config.utf8)).contexts.first)
    let version = try await KubeClient(context).get("/version")
    #expect(version["gitVersion"]?.string == "v1.31.0")
    let anonymous = try #require(try KubeConfig.parse(Data(config.replacingOccurrences(of: "client-", with: "unused-").utf8)).contexts.first)
    await #expect(throws: (any Error).self) { _ = try await KubeClient(anonymous).get("/version") }
}

@Test func usageReadsAsKubectlTopShowsIt() throws {
    #expect(KubeUsage.quantity("250m") == 0.25)
    #expect(KubeUsage.quantity("123456789n")! > 0.1234 && KubeUsage.quantity("123456789n")! < 0.1235)
    #expect(KubeUsage.quantity("123Mi") == 128_974_848, "\(String(describing: KubeUsage.quantity("123Mi")))")
    #expect(KubeUsage.quantity("1G") == 1e9)
    #expect(KubeUsage.quantity("2") == 2)
    #expect(KubeUsage.quantity("x") == nil)
    let pods = try #require(JSONNode.parse(#"""
    {"items":[{"metadata":{"name":"web","namespace":"shop"},"containers":[{"usage":{"cpu":"2000000n","memory":"10Mi"}},{"usage":{"cpu":"3m","memory":"6Mi"}}]}]}
    """#))
    let usage = KubeKind.usage(of: pods)
    #expect(usage["shop/web"] == KubeUsage(millicores: 5, bytes: 16 * 1_048_576))
    #expect(usage["shop/web"]?.cpu == "5m" && usage["shop/web"]?.memory == "16.0Mi")
    let nodes = try #require(JSONNode.parse(#"{"items":[{"metadata":{"name":"n1"},"usage":{"cpu":"500m","memory":"2Gi"}}]}"#))
    let node = try #require(JSONNode.parse(#"{"metadata":{"name":"n1","uid":"u"},"status":{"allocatable":{"cpu":"2","memory":"8Gi"}}}"#))
    let rows = KubeKind.nodes.rows([node], usage: KubeUsageContext(nodes: KubeKind.usage(of: nodes)))
    #expect(rows[0].cells[1...2].map(\.text) == ["500m (25%)", "2.0Gi (25%)"])
    #expect(rows[0].cells[1].ratio == 0.25 && rows[0].cells[1].tone == .ok)
    // A pod's usage is a share of its limit; over 90% turns red.
    let pod = try #require(JSONNode.parse(#"{"metadata":{"name":"web","namespace":"shop","ownerReferences":[{"kind":"ReplicaSet","name":"web-5d8f","controller":true}]},"spec":{"containers":[{"resources":{"limits":{"cpu":"5m","memory":"16Mi"}}}]}}"#))
    let podRow = try #require(KubeKind.pods.rows([pod], usage: KubeUsageContext(pods: usage)).first)
    #expect(podRow.cells[3].text == "5m (100%)" && podRow.cells[3].tone == .failure)
    #expect(podRow.cells[6].link == KubeLink(kind: "deployments", name: "web", namespace: "shop"))
    #expect(KubeUsage.cores(1.25) == "1.25" && KubeUsage.cores(12.5) == "12.5" && KubeUsage.binary(693 * 0x1p30) == "693Gi")
    #expect(KubeKind.deployments.scales && !KubeKind.daemonSets.scales && KubeKind.daemonSets.restarts && !KubeKind.pods.restarts)
}

/// `STUDIO_KUBE_CHANGE` is `namespace/deployment` in the `STUDIO_KUBE_LIVE` context: a scale,
/// a restart and a pod delete are sent as dry runs — the API server checks them and keeps nothing.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KUBE_CHANGE"] != nil))
func changesAreCheckedByTheAPIServer() async throws {
    let environment = ProcessInfo.processInfo.environment
    let parts = environment["STUDIO_KUBE_CHANGE"]!.split(separator: "/").map(String.init)
    let context = try #require(try await KubeConfig.load().contexts.first { $0.name == environment["STUDIO_KUBE_LIVE"] })
    let client = try KubeClient(context)
    let deployment = try await client.get(KubeKind.deployments.path(of: parts[1], namespace: parts[0]))
    let replicas = deployment.at("spec", "replicas")?.int ?? 1
    try await client.scale(.deployments, name: parts[1], namespace: parts[0], replicas: replicas + 1, dryRun: true)
    try await client.restart(.deployments, name: parts[1], namespace: parts[0], dryRun: true)
    let after = try await client.get(KubeKind.deployments.path(of: parts[1], namespace: parts[0]))
    #expect(after.at("spec", "replicas")?.int == replicas)
    #expect(after.at("metadata", "resourceVersion")?.string == deployment.at("metadata", "resourceVersion")?.string)
    let pods = KubeKind.pods.rows(of: try await client.get(KubeKind.pods.path(namespace: parts[0])))
    let pod = try #require(pods.first { $0.name.hasPrefix(parts[1] + "-") })
    try await client.deletePod(pod.name, namespace: parts[0], dryRun: true)
    #expect(try await client.get(KubeKind.pods.path(of: pod.name, namespace: parts[0])).at("metadata", "deletionTimestamp") == nil)
}

@Test func theOverviewAddsUpWhatTheNodesGiveAndThePodsAskFor() throws {
    let nodes = try #require(JSONNode.parse(#"""
    [{"metadata":{"name":"a"},"status":{"conditions":[{"type":"Ready","status":"True"}],"allocatable":{"cpu":"4","memory":"8Gi","pods":"110"},"capacity":{"cpu":"4","memory":"8Gi"}}},
     {"metadata":{"name":"b"},"status":{"conditions":[{"type":"Ready","status":"False"}],"allocatable":{"cpu":"2","memory":"4Gi","pods":"110"},"capacity":{"cpu":"2","memory":"4Gi"}}}]
    """#)).items
    let pods = try #require(JSONNode.parse(#"""
    [{"metadata":{"name":"p"},"spec":{"containers":[{"resources":{"requests":{"cpu":"250m","memory":"128Mi"},"limits":{"cpu":"1"}}}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"state":{"running":{}}}]}},
     {"metadata":{"name":"q"},"spec":{"containers":[{}]},"status":{"phase":"Pending"}},
     {"metadata":{"name":"done"},"spec":{"containers":[{"resources":{"requests":{"cpu":"5"}}}]},"status":{"phase":"Succeeded"}}]
    """#)).items
    var overview = KubeOverview()
    overview.take(nodes: nodes, usage: ["/a": KubeUsage(millicores: 1500, bytes: 0x1p30)], namespaced: false)
    #expect(overview.nodes?.total == 2 && overview.nodes?.ready == 1)
    #expect(overview.cpu.allocatable == 6 && overview.memory.allocatable == 12 * 0x1p30 && overview.cpu.usage == 1.5)
    overview.take(pods: pods, usage: nil, namespaced: false)
    #expect(overview.pods?.running == 2 && overview.pods?.allocatable == 220)
    #expect(overview.cpu.requests == 0.25 && overview.cpu.limits == 1 && overview.memory.requests == 128 * 0x1p20)
    let health = try #require(overview.workloads["pods"])
    #expect(health.total == 3 && health.ok == 2 && health.warning == 1 && health.failure == 0)
    let deployment = try #require(JSONNode.parse(#"{"spec":{"replicas":2},"status":{"readyReplicas":0}}"#))
    overview.take(.deployments, items: [deployment])
    #expect(overview.workloads["deployments"]?.failure == 1)
}

@Test func detailsSayWhatAPodRunsWithoutSecrets() throws {
    let pod = try #require(JSONNode.parse(#"""
    {"metadata":{"name":"web","namespace":"shop","labels":{"app":"web"},"annotations":{"kubectl.kubernetes.io/last-applied-configuration":"{}"}},
     "spec":{"nodeName":"n1","containers":[{"name":"main","image":"nginx:1","ports":[{"containerPort":80}],
       "env":[{"name":"MODE","value":"prod"},{"name":"PASSWORD","valueFrom":{"secretKeyRef":{"name":"db","key":"password"}}}],
       "volumeMounts":[{"name":"conf","mountPath":"/etc/conf","readOnly":true}]}],
       "volumes":[{"name":"conf","configMap":{"name":"web-conf"}}]},
     "status":{"phase":"Running","containerStatuses":[{"name":"main","ready":true,"restartCount":1,"state":{"running":{}}}]}}
    """#))
    let sections = KubeKind.pods.details(of: pod)
    #expect(sections.map(\.id) == ["Overview", "Pod", "Containers", "Volumes", "Labels"])
    guard case .containers(let containers) = sections[2] else { Issue.record("no containers"); return }
    #expect(containers[0].image == "nginx:1" && containers[0].ports == ["80/TCP"] && containers[0].mounts == ["/etc/conf ← conf (ro)"])
    #expect(containers[0].env.map(\.value) == ["prod", "secret db:password"])
    guard case .fields(_, let volumes) = sections[3] else { Issue.record("no volumes"); return }
    #expect(volumes[0].link == KubeLink(kind: "configmaps", name: "web-conf", namespace: "shop"))
    guard case .fields(_, let overview) = sections[0] else { Issue.record("no overview"); return }
    #expect(overview[0].value == "Pod (v1)")
}

/// Production by its name, preprod and nonprod not: a project's preprod cluster was taken for production and left out.
@Test func preprodIsNotProduction() {
    #expect(KubeContext.namesProduction("lime-yc-prod"))
    #expect(KubeContext.namesProduction("kubernetes-k2-managed-k8s-prod-samarin"))
    #expect(KubeContext.namesProduction("Production"))
    #expect(KubeContext.namesProduction("preprod-and-prod"))
    #expect(!KubeContext.namesProduction("kubernetes-k2-managed-k8s-preprod-2"))
    #expect(!KubeContext.namesProduction("pre-prod"))
    #expect(!KubeContext.namesProduction("nonprod_eu"))
    #expect(!KubeContext.namesProduction("lime-test-k2"))
}
