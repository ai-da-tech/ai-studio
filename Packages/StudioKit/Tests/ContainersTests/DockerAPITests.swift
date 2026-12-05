import Foundation
import Synchronization
import Testing
@testable import Containers

/// An engine in memory: answers by method and path, keeps what was asked.
final class FakeDocker: DockerTransport {
    let asked = Mutex<[String]>([])
    let answers: [String: (Int, String)]

    init(_ answers: [String: (Int, String)]) { self.answers = answers }

    func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
        asked.withLock { $0.append("\(method) \(path)") }
        let (status, text) = answers["\(method) \(path)"] ?? (404, #"{"message":"No such thing"}"#)
        return (status, Data(text.utf8))
    }
}

@Suite struct DockerAPITests {
    @Test func listsContainersWithTheirComposeProjectAndPorts() async throws {
        let list = #"""
        [{"Id":"abc123","Names":["/shop-db-1"],"Image":"postgres:17","State":"running","Status":"Up 3 minutes",
          "Labels":{"com.docker.compose.project":"shop","com.docker.compose.service":"db"},
          "Ports":[{"PrivatePort":5432,"PublicPort":5432,"Type":"tcp"},{"PrivatePort":5432,"PublicPort":5432,"Type":"tcp"}]},
         {"Id":"def456","Names":["/scratch"],"Image":"alpine","State":"exited","Status":"Exited (0) 1 hour ago","Labels":{},"Ports":[]}]
        """#
        let api = DockerAPI(transport: FakeDocker(["GET /containers/json?all=1": (200, list)]))
        let containers = try await api.containers()
        #expect(containers.map(\.name) == ["shop-db-1", "scratch"])
        #expect(containers[0].project == "shop" && containers[0].service == "db" && containers[0].isRunning)
        #expect(containers[0].ports == ["5432→5432/tcp"])
        #expect(containers[1].project == nil && !containers[1].isRunning)
    }

    @Test func failuresCarryTheEnginesMessage() async {
        let api = DockerAPI(transport: FakeDocker(["POST /containers/x/start": (500, #"{"message":"port is already allocated"}"#)]))
        await #expect { try await api.start("x") } throws: { ($0 as? EngineError)?.message == "port is already allocated" }
    }

    @Test func aPullThatFailsInItsStreamFails() async {
        let api = DockerAPI(transport: FakeDocker(["POST /images/create?fromImage=nope&tag=latest": (200, #"{"status":"Pulling"}"# + "\n" + #"{"error":"pull access denied"}"#)]))
        await #expect { try await api.pull("nope") } throws: { ($0 as? EngineError)?.message == "pull access denied" }
    }

    @Test func readsChunkedAnswersAndMultiplexedLogs() throws {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        let (status, body) = try HTTPResponse.parse(Data(raw.utf8))
        #expect(status == 200 && String(decoding: body, as: UTF8.self) == "hello world")
        var frames = Data([1, 0, 0, 0, 0, 0, 0, 3]) + Data("out".utf8)
        frames += Data([2, 0, 0, 0, 0, 0, 0, 4]) + Data("err\n".utf8)
        #expect(String(decoding: DockerAPI.demultiplexed(frames), as: UTF8.self) == "outerr\n")
        #expect(String(decoding: DockerAPI.demultiplexed(Data("plain tty\n".utf8)), as: UTF8.self) == "plain tty\n")
    }
}
