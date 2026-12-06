import AgentKit
import Foundation
import Synchronization
import Testing
@testable import Containers

@Suite struct DockerToolsTests {
    private func tool(_ name: String, _ docker: FakeDocker) throws -> any Tool {
        try #require(DockerTools(api: DockerAPI(transport: docker)).tools.first { $0.spec.name == name })
    }

    /// One frame of Docker's multiplexed stream: stdout (1) or stderr (2), then its size.
    private func frame(_ text: String, stream: UInt8 = 1) -> String {
        let bytes = Array(text.utf8)
        let size = UInt32(bytes.count)
        let header: [UInt8] = [stream, 0, 0, 0, UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
        return String(decoding: header + bytes, as: UTF8.self)
    }

    @Test func risksAreReadWriteAndAskingForRemoveAndExec() throws {
        let docker = FakeDocker([:])
        #expect(try tool("docker_containers", docker).spec.risk == .read)
        #expect(try tool("docker_logs", docker).spec.risk == .read)
        let control = try tool("docker_control", docker)
        #expect(control.spec.risk == .write && !control.spec.alwaysAsks)
        #expect(control.spec(for: .object(["action": .string("remove")])).alwaysAsks)
        #expect(!control.spec(for: .object(["action": .string("stop")])).alwaysAsks)
        let exec = try tool("docker_exec", docker)
        #expect(exec.spec.risk == .external && exec.spec.alwaysAsks)
    }

    @Test func listsControlsAndReadsLogs() async throws {
        let docker = FakeDocker([
            "GET /containers/json?all=1": (200, #"[{"Id":"abc","Names":["/web-1"],"Image":"nginx","State":"running","Status":"Up 2 minutes","Labels":{"com.docker.compose.project":"shop","com.docker.compose.service":"web"},"Ports":[{"PrivatePort":80,"PublicPort":8080,"Type":"tcp"}]}]"#),
            "POST /containers/web-1/restart": (204, ""),
            "GET /containers/web-1/logs?stdout=1&stderr=1&timestamps=0&tail=50": (200, frame("ready\n")),
        ])
        let list = try await tool("docker_containers", docker).call(.object([:]))
        #expect(list.content == "web-1 — nginx — running (Up 2 minutes) — compose shop/web — ports 8080→80/tcp")
        let restart = try await tool("docker_control", docker).call(.object(["container": .string("web-1"), "action": .string("restart")]))
        #expect(!restart.isError)
        #expect(try await tool("docker_control", docker).call(.object(["container": .string("web-1"), "action": .string("explode")])).isError)
        let logs = try await tool("docker_logs", docker).call(.object(["container": .string("web-1"), "lines": .number(50)]))
        #expect(logs.content == "ready\n")
    }

    @Test func execRunsTheCommandAndReportsItsExitCode() async throws {
        let docker = FakeDocker([
            "POST /containers/db/exec": (201, #"{"Id":"e1"}"#),
            "POST /exec/e1/start": (200, frame("1 row\n") + frame("warning\n", stream: 2)),
            "GET /exec/e1/json": (200, #"{"ExitCode":3}"#),
        ])
        let result = try await tool("docker_exec", docker).call(.object(["container": .string("db"), "command": .string("psql -c 'select 1'")]))
        #expect(result.content == "1 row\nwarning\n[exit code 3]")
        #expect(result.isError)
        #expect(docker.asked.withLock { $0 } == ["POST /containers/db/exec", "POST /exec/e1/start", "GET /exec/e1/json"])
    }
}
