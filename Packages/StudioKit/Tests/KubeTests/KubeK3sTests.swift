import Foundation
import Testing
@testable import Kube

struct KubeK3sTests {
    @Test func destinationsAndNamesAreRead() {
        #expect(KubeK3s.host(of: "ubuntu@203.0.113.10") == "203.0.113.10")
        #expect(KubeK3s.host(of: "edge") == "edge")
        #expect(KubeK3s.suggestedContext(for: "ubuntu@node1.example.com") == "k3s-node1-example-com")
        #expect(KubeK3s.isDestination("ubuntu@10.0.0.5"))
        #expect(!KubeK3s.isDestination("-oProxyCommand=x"))
        #expect(!KubeK3s.isDestination("a b"))
        #expect(KubeK3s.workers(in: "ubuntu@10.0.0.11, ubuntu@10.0.0.12 edge") == ["ubuntu@10.0.0.11", "ubuntu@10.0.0.12", "edge"])
        #expect(KubeK3s.workers(in: "") == [])
        #expect(KubeK3s.workers(in: "ok; rm -rf") == nil)
        #expect(KubeK3s.isChannel("stable"))
        #expect(KubeK3s.isChannel("v1.31.4+k3s1"))
        #expect(!KubeK3s.isChannel("v1.31; reboot"))
        #expect(!KubeK3s.isChannel("newest"))
    }

    @Test func scriptsAreAsTheExtensionWritesThem() {
        let options = KubeK3s.Options(server: "ubuntu@edge", port: 2222, address: "203.0.113.10", channel: "v1.31.4+k3s1", traefik: false, context: "k3s-edge")
        let server = KubeK3s.serverScript(options)
        #expect(server.contains("curl -sfL https://get.k3s.io | $SUDO env INSTALL_K3S_VERSION='v1.31.4+k3s1' sh -s - server --tls-san '203.0.113.10' --write-kubeconfig-mode 600 --disable traefik"))
        #expect(server.contains("$SUDO cat /var/lib/rancher/k3s/server/node-token > ~/.kube/ai-studio-k3s-token"))
        let worker = KubeK3s.workerScript(serverURL: options.serverURL, token: "K10ab'c", channel: "stable")
        #expect(worker.contains("INSTALL_K3S_CHANNEL='stable' K3S_URL='https://203.0.113.10:6443' K3S_TOKEN='K10ab'\\''c' sh -s - agent"))
        #expect(KubeK3s.sshArguments("ubuntu@edge", options: options, interactive: false) ==
                ["-o", "BatchMode=yes", "-p", "2222", "-o", "StrictHostKeyChecking=accept-new", "ubuntu@edge"])
        let command = KubeK3s.terminalCommand("ubuntu@edge", script: "echo 'hi'", options: options)
        #expect(command.prefix(4) == ["/usr/bin/ssh", "-t", "-p", "2222"])
        #expect(command.last?.hasPrefix("sh -c 'echo '\\''hi'\\'''; status=$?") == true)
        #expect(KubeK3s.Options(server: "s", address: "fd00::5", context: "c").serverURL == "https://[fd00::5]:6443")
    }

    @Test func theKubeconfigIsPointedAndNamed() {
        let k3s: [String: Any] = [
            "clusters": [["name": "default", "cluster": ["server": "https://127.0.0.1:6443", "certificate-authority-data": "Q0E="]]],
            "users": [["name": "default", "user": ["client-certificate-data": "Q0VSVA=="]]],
            "contexts": [["name": "default", "context": ["cluster": "default", "user": "default"]]],
            "current-context": "default",
        ]
        let file = KubeK3s.rewrite(k3s, address: "203.0.113.10", context: "k3s-edge")
        let cluster = (file["clusters"] as? [[String: Any]])?.first
        #expect(cluster?["name"] as? String == "k3s-edge")
        #expect((cluster?["cluster"] as? [String: Any])?["server"] as? String == "https://203.0.113.10:6443")
        #expect((cluster?["cluster"] as? [String: Any])?["certificate-authority-data"] as? String == "Q0E=")
        #expect((file["users"] as? [[String: Any]])?.first?["name"] as? String == "k3s-edge-admin")
        let context = (file["contexts"] as? [[String: Any]])?.first
        #expect(context?["name"] as? String == "k3s-edge")
        #expect((context?["context"] as? [String: Any])?["user"] as? String == "k3s-edge-admin")
        #expect(file["current-context"] as? String == "k3s-edge")
        let six = KubeK3s.rewrite(k3s, address: "fd00::5", context: "c")
        #expect(((six["clusters"] as? [[String: Any]])?.first?["cluster"] as? [String: Any])?["server"] as? String == "https://[fd00::5]:6443")
    }
}

/// k3s installed over SSH on a Lima machine of the test's (`STUDIO_K3S_SSH_LIVE=<the machine's ssh.config>`, host
/// `lima-k3s-ssh`, whose port 6443 Lima forwards to this Mac): the server script, the token and kubeconfig read with
/// a key login, the copies removed, the kubeconfig merged into a file of the test's and the cluster reached.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_SSH_LIVE"] != nil))
struct K3sOverSSH {
    @Test func aServerIsInstalledAndReached() async throws {
        let config = try #require(ProcessInfo.processInfo.environment["STUDIO_K3S_SSH_LIVE"])
        let options = KubeK3s.Options(server: "lima-k3s-ssh", address: "127.0.0.1", traefik: false, context: "k3s-live", sshOptions: ["-F", config])
        // Without a terminal: the machine's sudo asks no password.
        let remote = "sh -c \(KubeK3s.quote(KubeK3s.serverScript(options)))"
        _ = try await KubeLocalClusters.run(URL(filePath: "/usr/bin/ssh"), KubeK3s.sshArguments(options.server, options: options, interactive: false) + [remote],
                                            environment: ProcessInfo.processInfo.environment, line: nil)
        let token = try await KubeK3s.token(options)
        #expect(token.hasPrefix("K10"))
        let kubeconfig = try await KubeK3s.kubeconfig(options)
        await KubeK3s.cleanUp(options)
        await #expect(throws: (any Error).self) { try await KubeK3s.token(options) }

        let folder = FileManager.default.temporaryDirectory.appending(path: "k3s-ssh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appending(path: "config")
        let outcome = try await KubeConfigImport.merge(kubeconfig, into: target)
        #expect(outcome.added == ["k3s-live"])
        let context = try #require(try await KubeConfig.load(path: target.path(percentEncoded: false)).contexts.first { $0.name == "k3s-live" })
        #expect(try await KubeClient(context).version().contains("k3s"))
    }
}
