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

@Suite struct ManagedDockerTests {
    @Test func registrationIsLazyAndChangesRequireApproval() async throws {
        let docker = FakeDocker(["GET /version": (200, #"{"Version":"28"}"#)])
        let tools = DockerTools(api: DockerAPI(transport: docker)).managedTools { Issue.record("Already running") }
        #expect(docker.asked.withLock { $0.isEmpty })
        for name in ["docker_engine_start", "docker_run", "docker_pull"] {
            let spec = try #require(tools.first { $0.spec.name == name }).spec
            #expect(spec.alwaysAsks && spec.risk != .read)
        }
        let start = try #require(tools.first { $0.spec.name == "docker_engine_start" })
        #expect(try await !start.call(.object([:])).isError)
    }

    @Test func invalidRunOptionsNeverReachTheEngine() async throws {
        let docker = FakeDocker([:])
        let tools = DockerTools(api: DockerAPI(transport: docker)).managedTools { Issue.record("Unexpected startup") }
        let run = try #require(tools.first { $0.spec.name == "docker_run" })
        for name in [JSONValue.number(42), .string(""), .string("bad name"), .string("-test")] {
            #expect(try await run.call(.object(["image": .string("demo"), "name": name])).isError)
        }
        let ports = JSONValue.array([.string("8080:80"), .string("8080:81")])
        #expect(try await run.call(.object(["image": .string("demo"), "ports": ports])).isError)
        #expect(docker.asked.withLock { $0.isEmpty })
    }

    @Test func localRunValidatesPortsAndPreservesArguments() async throws {
        let docker = FakeDocker([
            "POST /containers/create?name=demo": (201, #"{"Id":"id"}"#),
            "POST /containers/id/start": (204, ""),
            "POST /images/create?fromImage=localhost%3A5000%2Fteam%2Fdemo&tag=1": (200, "{}")
        ])
        let tools = DockerTools(api: DockerAPI(transport: docker)).managedTools { Issue.record("Unexpected startup") }
        let run = try #require(tools.first { $0.spec.name == "docker_run" })
        for port in ["0:80", "8080:65536", "80", "0.0.0.0:80:80"] {
            #expect(try await run.call(.object(["image": .string("demo"), "ports": .array([.string(port)])])).isError)
        }
        #expect(docker.asked.withLock { $0.isEmpty })
        let pull = try #require(tools.first { $0.spec.name == "docker_pull" })
        let image = JSONValue.string("localhost:5000/team/demo:1")
        _ = try await pull.call(.object(["image": image]))
        _ = try await run.call(.object(["image": image, "name": .string("demo"),
                                        "command": .array([.string("echo"), .string("two words")]),
                                        "ports": .array([.string("8080:80")])]))
        let data = try #require(docker.creation.withLock { $0 })
        let body = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(body["Cmd"] == .array([.string("echo"), .string("two words")]))
        #expect(body["HostConfig"]?["PortBindings"]?["80/tcp"]?.arrayValue?.first?["HostIp"] == .string("127.0.0.1"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_AGENT_DOCKER"] == "1"))
    func liveEngineLifecycle() async throws {
        let engine = LimaDockerEngine()
        let before = await engine.state()
        try #require(before == .stopped || before == .running)
        let api = DockerAPI(socket: engine.socket)
        let tools = DockerTools(api: api).managedTools { try await engine.start(.standard) { _ in } }
        func invoke(_ name: String, _ args: [String: JSONValue] = [:]) async throws -> ToolResult {
            let tool = try #require(tools.first { $0.spec.name == name })
            return try await tool.call(.object(args))
        }
        let name = "studio-check-" + UUID().uuidString.lowercased()
        var created = false
        do {
            if before == .stopped { #expect(try await invoke("docker_engine_status").isError) }
            try #require(try await !invoke("docker_engine_start").isError)
            try #require(try await !invoke("docker_engine_status").isError)
            let image = JSONValue.string("alpine:latest")
            if try await !invoke("docker_images").content.contains("alpine:latest") {
                _ = try await invoke("docker_pull", ["image": image])
            }
            let run = try await invoke("docker_run", ["image": image, "name": .string(name),
                                                       "command": .array([.string("sleep"), .string("60")])])
            try #require(!run.isError)
            created = true
            #expect(try await invoke("docker_containers").content.contains(name))
            let result = try await invoke("docker_exec", ["container": .string(name), "command": .string("echo studio-ok")])
            #expect(!result.isError && result.content.contains("studio-ok"))
            try await api.removeContainer(name)
            created = false
        } catch {
            if created { try? await api.removeContainer(name) }
            if before == .stopped { try await engine.stop() }
            throw error
        }
        if before == .stopped { try await engine.stop() }
    }
}
