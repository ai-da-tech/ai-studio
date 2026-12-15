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
