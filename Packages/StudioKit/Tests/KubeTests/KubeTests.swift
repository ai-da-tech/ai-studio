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
    #expect(throws: KubeClient.Failure.self) { try KubeClient(contexts[3]) }
    #expect(throws: KubeClient.Failure.self) { try KubeClient(contexts[2]) }
}

@Test func podsShowTheirStatusAsKubectlDoes() throws {
    let list = try #require(JSONNode.parse(#"""
    {"items":[
     {"metadata":{"name":"web-1","namespace":"shop","uid":"1","creationTimestamp":"2026-12-06T10:00:00Z"},
      "spec":{"nodeName":"n1","containers":[{},{}]},
      "status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":2,"state":{"running":{}}},
                                                      {"ready":false,"restartCount":5,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
     {"metadata":{"name":"api-1","namespace":"shop","uid":"2","creationTimestamp":"2026-12-04T12:00:00Z"},
      "spec":{"containers":[{}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":0,"state":{"running":{}}}]}}]}
    """#))
    let now = try Date("2026-12-06T12:00:00Z", strategy: .iso8601)
    let rows = KubeKind.pods.rows(of: list, now: now)
    #expect(rows.map(\.name) == ["api-1", "web-1"])
    #expect(rows[1].cells == ["web-1", "shop", "1/2", "CrashLoopBackOff", "7", "n1", "2h"])
    #expect(rows[1].tone == .failure)
    #expect(rows[0].cells[3] == "Running" && rows[0].tone == .ok && rows[0].cells.last == "2d")
}

@Test func secretValuesAreNeverKept() throws {
    let list = try #require(JSONNode.parse(#"{"items":[{"metadata":{"name":"db","namespace":"a","managedFields":[{}]},"type":"Opaque","data":{"password":"c2VjcmV0"}}]}"#))
    let row = try #require(KubeKind.secrets.rows(of: list).first)
    #expect(row.cells[2...3] == ["Opaque", "1"])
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
