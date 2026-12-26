@testable import Environments
import Foundation
import Testing

/// This Mac standing in for a project's host whose own port `target` serves what the app asks of `port`.
private struct RelayHost: ProjectHost {
    var identity: String { "relayhost" }
    let target: Int
    let local = LocalHost()

    func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput { try await local.run(command, in: folder, timeout: timeout) }
    func read(_ path: String) async throws -> Data { try await local.read(path) }
    func write(_ data: Data, to path: String) async throws { try await local.write(data, to: path) }
    func list(_ folder: String) async throws -> [String] { try await local.list(folder) }
    func start(_ script: String, in folder: String) -> RunningCommand { local.start(script, in: folder) }
    func launch(_ command: String, in folder: String) -> ProcessLaunch { local.launch(command, in: folder) }
    func tunnel(to address: String, port: Int) -> ProcessLaunch? {
        ProcessLaunch(executable: "/usr/bin/nc", arguments: [address, String(target)])
    }
}

@Suite(.serialized) struct HostPortForwardsTests {
    /// A free port of this Mac's loopback.
    static func freePort() async throws -> Int {
        let output = try await LocalHost().run(#"python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'"#, in: "/", timeout: .seconds(20))
        return try #require(Int(output.output.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @Test func aPortOfThisMacIsTheHostsAndAnotherProgramsPortStaysItsOwn() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "forward-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("from the host".utf8).write(to: folder.appending(path: "hello.txt"))
        let target = try await Self.freePort()
        let server = LocalHost().start("exec python3 -m http.server \(target) --bind 127.0.0.1", in: folder.path(percentEncoded: false))
        defer { server.stop() }
        try await Task.sleep(for: .seconds(1))

        let forwards = HostPortForwards()
        defer { forwards.stopAll() }
        let port = try await Self.freePort()
        #expect(await forwards.forward(port, to: RelayHost(target: target)) == .forwarded)
        #expect(await forwards.forward(port, to: RelayHost(target: target)) == .forwarded)
        #expect(forwards.ports == [port])
        let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/hello.txt")!)
        #expect(String(decoding: data, as: UTF8.self) == "from the host")

        // The server's own port is taken: the app reaches that program.
        #expect(await forwards.forward(target, to: RelayHost(target: target)) == .taken)
        // This Mac needs no forward to itself.
        #expect(await forwards.forward(port, to: LocalHost()) == .direct)
    }
}

extension HostPortForwardsTests {
    /// An actual detached service must still answer through the Mac after sbx's idle timeout.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"] != nil), .timeLimit(.minutes(5)))
    func composeSurvivesIdleAndServesThroughSandboxForward() async throws {
        let name = try #require(ProcessInfo.processInfo.environment["STUDIO_DOCKER_LIVE"])
        let host = SandboxHost(name: name)
        let keepAlive = SandboxKeepAlive()
        keepAlive.hold(name)
        defer { keepAlive.release(name) }
        let port = try await Self.freePort()
        let marker = UUID().uuidString.lowercased()
        let folder = "/tmp/studio-\(marker)"
        let compose = """
        services:
          probe:
            image: python:3.12-slim
            command: ["python", "-m", "http.server", "8000", "--directory", "/site"]
            volumes: ["./site:/site:ro"]
            ports: ["127.0.0.1:\(port):8000"]
        """
        try await host.write(Data(compose.utf8), to: "\(folder)/compose.yaml")
        let cleanup = "docker compose down -v && rm -rf \(folder)"
        do {
            try await host.write(Data(marker.utf8), to: "\(folder)/site/index.html")
            let up = try await host.run("docker compose up -d", in: folder, timeout: .seconds(150))
            try #require(up.status == 0, "\(up.output)")
            try await Task.sleep(for: .seconds(36))
            let diagnostics = try await SandboxDiagnostics.read(from: host)
            #expect(diagnostics.engine != nil && diagnostics.compose != nil)
            #expect(diagnostics.memory != nil && diagnostics.disk != nil)
            #expect(diagnostics.containers.contains { $0.ports.contains(":\(port)->8000/tcp") })
            let forwards = HostPortForwards()
            defer { forwards.stopAll() }
            try #require(await forwards.forward(port, to: host) == .forwarded)
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/"))
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let (body, _) = try await URLSession.shared.data(for: request)
            #expect(body == Data(marker.utf8))
        } catch {
            _ = try? await host.run(cleanup, in: folder, timeout: .seconds(45))
            throw error
        }
        let down = try await host.run(cleanup, in: folder, timeout: .seconds(45))
        #expect(down.status == 0, "\(down.output)")
    }
}
