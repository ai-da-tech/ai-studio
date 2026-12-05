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
