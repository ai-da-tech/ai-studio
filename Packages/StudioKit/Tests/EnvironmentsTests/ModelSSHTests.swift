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
        try await waitForHealth(true, local: local, connection: connection)
        guard env["STUDIO_SSH_MODEL_GENERATE"] == "1" else { return }
        try await generate(local: local)
        if env["STUDIO_SSH_MODEL_RECOVERY"] == "1" {
            // The test fixture stops the model after the first completion, then restarts it.
            try await waitForHealth(false, local: local, connection: connection)
            try await waitForHealth(true, local: local, connection: connection)
            try await generate(local: local)
        }
        #expect(connection.isRunning)
    }

    private func waitForHealth(_ expected: Bool, local: Int, connection: RunningCommand) async throws {
        for _ in 0..<90 {
            try await Task.sleep(for: .milliseconds(500))
            try #require(connection.isRunning)
            if await ModelSSH.tunnelReady(local: local) == expected {
                try #require(connection.isRunning)
                return
            }
        }
        throw URLError(.timedOut)
    }

    private func generate(local: Int) async throws {
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(local)/completion"))
        var completion = URLRequest(url: endpoint, timeoutInterval: 15)
        completion.httpMethod = "POST"
        completion.setValue("application/json", forHTTPHeaderField: "Content-Type")
        completion.httpBody = Data(#"{"prompt":"Once upon a time","n_predict":8,"temperature":0}"#.utf8)
        let (bytes, response) = try await URLSession.shared.data(for: completion)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        let result = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect((result["tokens_predicted"] as? Int ?? 0) > 0)
        #expect((result["content"] as? String)?.isEmpty == false)
    }

    @Test func forwardingDiagnosticsDistinguishPolicyFromConnectionFailure() {
        typealias Failure = ModelSSH.ForwardFailure
        let generic = "channel 1: open failed: connect failed: open failed\n"
        let denied = "channel 12: open failed: administratively prohibited: open failed\r\n"
        let refused = "channel 3: open failed: connect failed: Connection refused\n"
        var diagnostics = ModelSSH.ForwardDiagnostics()
        #expect(diagnostics.consume("channel 2: open failed: connect ") == nil)
        #expect(diagnostics.consume("failed: Connection refused\n") == .refused)
        #expect(diagnostics.consume("unrelated log\n") == nil)
        #expect(Failure.latest(in: generic) == .channel)
        #expect(Failure.latest(in: generic + denied) == .prohibited)
        #expect(Failure.latest(in: denied + refused) == .refused)
        #expect(Failure.latest(in: "llama.cpp: Connection refused") == nil)
        #expect(Failure.latest(in: "channel x: open failed: connect failed: test") == nil)
    }

    @Test func healthCheckIsRestrictedToTheServerLoopback() throws {
        let ssh = try ModelSSH(SSHHost(host: "example.invalid"))
        let args = try ssh.healthArguments(port: 8080)
        #expect(args.contains("ClearAllForwardings=yes"))
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(args.last?.hasSuffix("http://127.0.0.1:8080/health") == true)
        #expect(throws: URLError.self) { try ssh.healthArguments(port: 0) }
        #expect(throws: URLError.self) { try ssh.healthArguments(port: 65536) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_DIRECT_HEALTH_HOST"] != nil))
    func liveDirectModelHealth() async throws {
        let env = ProcessInfo.processInfo.environment
        let host = try #require(env["STUDIO_DIRECT_HEALTH_HOST"])
        let port = try #require(Int(env["STUDIO_DIRECT_HEALTH_PORT"] ?? ""))
        let result = try await ModelSSH(SSHHost(host: host)).remoteHealth(port: port)
        #expect(result == .ready)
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
