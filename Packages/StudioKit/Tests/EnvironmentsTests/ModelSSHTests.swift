import Foundation
@testable import Environments
import Testing

@Suite struct ModelSSHTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SSH_MODEL_HOST"] != nil))
    func liveModelTunnel() async throws {
        let env = ProcessInfo.processInfo.environment
        let host = try #require(env["STUDIO_SSH_MODEL_HOST"])
        let remote = try #require(Int(env["STUDIO_SSH_MODEL_PORT"] ?? ""))
        let local = try #require(Int(env["STUDIO_SSH_LOCAL_PORT"] ?? ""))
        let ssh = try ModelSSH(SSHHost(host: host))
        let connection = try ssh.connect(local: local, remote: remote, start: nil)
        defer { connection.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(local)/health"))
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        var lastFailure = "No response"
        for _ in 0..<90 {
            try await Task.sleep(for: .milliseconds(500))
            try #require(connection.isRunning)
            do {
                let (bytes, response) = try await URLSession.shared.data(for: request)
                lastFailure = "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                if (response as? HTTPURLResponse)?.statusCode == 200,
                    let status = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                    status["status"] as? String == "ok", connection.isRunning {
                    return
                }
            } catch { lastFailure = error.localizedDescription }
        }
        Issue.record("The forwarded model did not report readiness. \(lastFailure)")
    }

    @Test func strictLoopbackForwarding() throws {
        let ssh = try ModelSSH(SSHHost(host: "example.invalid"))
        let args = try ssh.arguments(local: 18080, remote: 8080, start: nil)
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(!args.contains("StrictHostKeyChecking=accept-new"))
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("127.0.0.1:18080:127.0.0.1:8080"))
        #expect(args.contains("-N"))
        let managed = try ssh.arguments(local: 18080, remote: 8080, start: Data("model path".utf8))
        #expect(managed.contains("-tt"))
        #expect(managed.last?.contains("model path") == false)
        #expect(throws: URLError.self) { try ssh.arguments(local: 0, remote: 8080, start: nil) }
        #expect(throws: CocoaError.self) { try ModelSSH(SSHHost(host: "-invalid")) }
    }
}
