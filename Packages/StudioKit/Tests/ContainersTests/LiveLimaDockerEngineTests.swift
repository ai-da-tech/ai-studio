import Foundation
import Testing
import Updates
@testable import Containers

/// The real engine: Lima from its release into AI Studio's folder, the machine made and started, Docker answering
/// on the socket. `STUDIO_LIVE_LIMA=1`; it downloads Lima and an Ubuntu image the first time.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_LIMA"] == "1"))
struct LiveLimaDockerEngineTests {
    @Test(.timeLimit(.minutes(30))) func dockerAnswersOnTheSocket() async throws {
        let lima = LimaDockerEngine.tool()
        if lima.installed() == nil {
            let release = try await lima.latest()
            try await lima.install(release)
        }
        let engine = LimaDockerEngine(lima: lima)
        if await engine.state() != .running {
            try await engine.start(.standard) { print("lima:", $0) }
        }
        #expect(await engine.state() == .running)
        if engine.hidesSME { #expect(try await engine.kernelHidesSME()) }
        let curl = Process()
        curl.executableURL = URL(filePath: "/usr/bin/curl")
        curl.arguments = ["-s", "--unix-socket", engine.socket.path(percentEncoded: false), "http://docker/version"]
        let pipe = Pipe()
        curl.standardOutput = pipe
        try curl.run()
        curl.waitUntilExit()
        let version = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        print("docker:", version)
        #expect(version.contains("\"ApiVersion\""))
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_LIMA"] == "1"))
struct LiveDockerAPITests {
    @Test func pullsListsAndReadsLogsThroughTheAPI() async throws {
        let api = DockerAPI(socket: LimaDockerEngine().socket)
        #expect(try await api.version().hasPrefix("2"))
        try await api.pull("alpine:latest")
        #expect(try await api.images().contains { $0.tags.contains("alpine:latest") })
        print("containers:", try await api.containers().map { "\($0.name) \($0.state)" })
    }
}

/// Ports published again on a test container of ours, then put back:
/// `STUDIO_LIVE_DOCKER_SOCKET=<socket> STUDIO_LIVE_DOCKER_CONTAINER=<name>`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_DOCKER_CONTAINER"] != nil))
struct LiveDockerPortsTests {
    @Test func publishesPortsAndPutsThemBack() async throws {
        let environment = ProcessInfo.processInfo.environment
        let api = DockerAPI(socket: URL(fileURLWithPath: try #require(environment["STUDIO_LIVE_DOCKER_SOCKET"])))
        let name = try #require(environment["STUDIO_LIVE_DOCKER_CONTAINER"])
        let before = try #require(try await api.containers().first { $0.name == name })
        let ports = try await api.ports(of: before.id).filter { $0.container != 39_999 }
        let added = ports + [DockerPort(host: 39_999, container: 39_999)]
        let id = try await api.publish(before.id, ports: added)
        let after = try #require(try await api.containers().first { $0.name == name })
        #expect(after.id == id && after.id != before.id && (after.isRunning == before.isRunning) && after.volumes == before.volumes)
        #expect(Set(try await api.ports(of: id)) == Set(added))
        #expect(try await api.containers().filter { $0.name.hasPrefix(name + "-replaced") }.isEmpty)
        let back = try await api.publish(id, ports: ports)
        #expect(Set(try await api.ports(of: back)) == Set(ports))
    }
}
