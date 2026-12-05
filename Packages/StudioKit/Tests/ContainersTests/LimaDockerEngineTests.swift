import Foundation
import Synchronization
import Testing
import Updates
@testable import Containers

/// limactl as a script of answers: what it was asked, and what it says.
final class FakeRunner: CommandRunning {
    let calls = Mutex<[[String]]>([])
    let answer: @Sendable ([String]) -> (Int32, String)

    init(answer: @escaping @Sendable ([String]) -> (Int32, String)) { self.answer = answer }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             line: (@Sendable (String) -> Void)?) async throws -> (status: Int32, output: String) {
        #expect(environment["LIMA_HOME"]?.hasSuffix("/lima") == true)
        calls.withLock { $0.append(arguments) }
        let (status, output) = answer(arguments)
        output.split(separator: "\n").forEach { line?(String($0)) }
        return (status, output)
    }
}

@Suite struct LimaDockerEngineTests {
    /// A Lima that looks installed, in a folder of its own.
    static func installedLima() throws -> (ReleaseTool, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "lima-engine-\(UUID().uuidString.prefix(8))")
        let folder = root.appending(path: "tools")
        try FileManager.default.createDirectory(at: folder.appending(path: "v2.3.0/bin"), withIntermediateDirectories: true)
        let program = folder.appending(path: "v2.3.0/bin/limactl")
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
        try Data("v2.3.0".utf8).write(to: folder.appending(path: "current"))
        return (LimaDockerEngine.tool(in: folder), root)
    }

    @Test func readsTheMachinesStateFromLimasList() {
        let list = #"{"name":"other","status":"Running"}"# + "\n" + #"{"name":"docker","status":"Stopped","dir":"/x"}"#
        #expect(LimaDockerEngine.state(of: "docker", in: list) == .stopped)
        #expect(LimaDockerEngine.state(of: "docker", in: #"{"name":"docker","status":"Running"}"#) == .running)
        #expect(LimaDockerEngine.state(of: "docker", in: "") == .notCreated)
        #expect(LimaDockerEngine.state(of: "docker", in: #"{"name":"docker","status":"Broken"}"#) == .failed("The machine is Broken."))
    }

    @Test func theFirstStartMakesTheMachineAndLaterOnesStartIt() async throws {
        let (lima, root) = try Self.installedLima()
        defer { try? FileManager.default.removeItem(at: root) }
        let created = Mutex(false)
        let runner = FakeRunner { arguments in
            switch arguments.first {
            case "list": return (0, created.withLock { $0 } ? #"{"name":"docker","status":"Stopped"}"# : "")
            case "start":
                created.withLock { $0 = true }
                return (0, #"time="2026-12-05" level=info msg="Downloading the image (ubuntu-24.04)""#)
            default: return (0, "")
            }
        }
        let engine = LimaDockerEngine(lima: lima, home: root.appending(path: "lima"), runner: runner)
        #expect(await engine.state() == .notCreated)
        let heard = Mutex<[String]>([])
        let resources = EngineResources(cpus: 4, memoryGiB: 8, diskGiB: 100)
        try await engine.start(resources) { line in heard.withLock { $0.append(line) } }
        try await engine.start(resources) { _ in }
        let starts = runner.calls.withLock { $0.filter { $0.first == "start" } }
        #expect(starts[0].contains("template:docker-rootful") && starts[0].contains("--vm-type=vz") && starts[0].contains("--rosetta"))
        #expect(starts[0].contains("--memory=8") && starts[0].contains("--mount-writable"))
        #expect(starts[1] == ["start", "--tty=false", "docker"])
        #expect(heard.withLock { $0 } == ["Downloading the image (ubuntu-24.04)"])
        #expect(engine.socket.path(percentEncoded: false).hasSuffix("lima/docker/sock/docker.sock"))
    }

    @Test func withoutLimaItSaysSo() async {
        let engine = LimaDockerEngine(lima: LimaDockerEngine.tool(in: FileManager.default.temporaryDirectory.appending(path: "none-\(UUID())")),
                                      runner: FakeRunner { _ in (0, "") })
        #expect(await engine.state() == .notInstalled)
    }

    @Test func pluginAssetsAreThoseOfTheirReleases() {
        #expect(DockerPlugins.buildx().assetName("v0.39.1") == "buildx-v0.39.1.darwin-arm64")
        #expect(DockerPlugins.compose().assetName("v5.8.1") == "docker-compose-darwin-aarch64")
        #expect(LimaDockerEngine.tool().assetName("v2.3.0") == "lima-2.3.0-Darwin-arm64.tar.gz")
    }
}
