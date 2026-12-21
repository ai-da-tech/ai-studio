import AgentKit
import Foundation
import Testing
@testable import Containers

@Suite struct DockerWorkflowTests {
    @Test func explicitStartRecoversOnlyTheSelectedEngine() async throws {
        actor Engine: DockerTransport {
            var starts = 0
            func start() { starts += 1 }
            func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
                guard starts > 0 else { throw EngineError("Stopped") }
                return (200, Data(#"{"Version":"28"}"#.utf8))
            }
        }
        let main = Engine(), intel = Engine()
        let tools = DockerTools(api: DockerAPI(transport: intel)).managedTools(engineName: "Intel x86_64") { await intel.start() }
        let status = try #require(tools.first { $0.spec.name == "docker_engine_status" })
        let start = try #require(tools.first { $0.spec.name == "docker_engine_start" })
        let before = try await status.call(.object([:]))
        #expect(before.isError && before.content.contains("Intel x86_64") && before.content.contains("docker_engine_start"))
        #expect(start.spec.alwaysAsks && start.spec.description.contains("Intel x86_64"))
        #expect(await intel.starts == 0)
        _ = try await start.call(.object([:]))
        _ = try await start.call(.object([:]))
        #expect(try await !status.call(.object([:])).isError)
        #expect(await intel.starts == 1)
        #expect(await main.starts == 0)
    }

    @Test func discoveryDoesNotProbeAndGuidanceArrivesOnDemand() async throws {
        let transport = FakeDocker(["GET /version": (200, #"{"Version":"28"}"#)])
        let tools = DockerTools(api: DockerAPI(transport: transport)).managedTools(allowsStart: false) {
            Issue.record("Unexpected start")
        }
        let catalog = ToolLoading.specs(tools, conversation: [.user("Build the Swift release")])
        #expect(!catalog.contains { $0.description.contains("Check docker_containers before creating") })
        #expect(transport.asked.withLock { $0.isEmpty })
        let status = try #require(tools.first { $0.spec.name == "docker_engine_status" })
        let ready = try await status.call(.object([:]))
        #expect(ready.content.contains("Check docker_containers before creating"))
        #expect(transport.asked.withLock { $0 } == ["GET /version"])
    }

    @Test func unavailableManualEngineDoesNotBlockUnrelatedWork() async throws {
        let transport = FakeDocker([:])
        let tools = DockerTools(api: DockerAPI(transport: transport)).managedTools(allowsStart: false) {
            Issue.record("Unexpected start")
        }
        let status = try #require(tools.first { $0.spec.name == "docker_engine_status" })
        let result = try await status.call(.object([:]))
        #expect(result.isError && result.content.contains("Otherwise continue without Docker"))
        #expect(!result.content.contains("docker_engine_start"))
        #expect(transport.asked.withLock { $0 } == ["GET /version"])
    }

    @Test func manualEngineStillOffersContainerToolsWithoutAStartAction() {
        let tools = DockerTools(api: DockerAPI(transport: FakeDocker([:]))).managedTools(allowsStart: false) {
            Issue.record("Unexpected start")
        }
        let names = Set(tools.map { $0.spec.name })
        #expect(names.contains("docker_engine_status"))
        #expect(names.contains("docker_containers"))
        #expect(!names.contains("docker_engine_start"))
    }

    @Test func diagnosticsExcludeSecretsAndWritesRequireApproval() async throws {
        let docker = FakeDocker(["GET /containers/db/json": (200, #"{"State":{"Status":"exited","ExitCode":137,"OOMKilled":true,"Health":{"Status":"unhealthy","Log":["secret"]}},"Config":{"Env":["PASSWORD=secret"]}}"#)])
        let tools = DockerTools(api: DockerAPI(transport: docker)).managedTools { Issue.record("Unexpected start") }
        for tool in tools where tool.spec.risk != .read && tool.spec.name != "docker_control" {
            #expect(tool.spec.alwaysAsks)
        }
        let check = try #require(tools.first { $0.spec.name == "docker_diagnose" })
        let report = try await check.call(.object(["container": .string("db")])).content
        #expect(report.contains("137") && report.contains("OOMKilled") && report.contains("unhealthy"))
        #expect(!report.contains("secret"))
        let run = try #require(tools.first { $0.spec.name == "docker_run" })
        for option: [String: JSONValue] in [
            ["environment": .array([.string("INVALID")])], ["network": .string("host")],
            ["volumes": .array([.string("/Users:/data")])], ["network": .string("container:admin")]
        ] {
            await #expect(throws: EngineError.self) {
                try await run.call(.object(option.merging(["image": .string("demo")]) { a, _ in a }))
            }
        }
        #expect(docker.asked.withLock { $0.count } == 1)
    }

    @Test func probeDeadlineCancelsSlowVersion() async throws {
        struct Slow: DockerTransport {
            func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
                try await Task.sleep(for: .seconds(60))
                return (200, Data())
            }
        }
        let start = ContinuousClock.now
        await #expect(throws: EngineError.self) {
            try await DockerAPI(transport: Slow()).probe(until: start + .milliseconds(50))
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_DOCKER_PROJECT"] == "1"))
    func localProject() async throws {
        let engine = LimaDockerEngine()
        let before = await engine.state()
        try #require(before == .stopped || before == .running)
        let api = DockerAPI(socket: engine.socket)
        let docker = DockerTools(api: api)
        let name = "studio-test-" + UUID().uuidString.lowercased()
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try "FROM scratch\nCOPY compose.yaml /compose.yaml\n".write(to: root.appending(path: "Dockerfile"), atomically: true, encoding: .utf8)
        try "services:\n  demo:\n    image: alpine:latest\n    command: [sleep, '90']\n".write(to: root.appending(path: "compose.yaml"), atomically: true, encoding: .utf8)
        let env = ProcessInfo.processInfo.environment
        let compose = try #require(env["STUDIO_TEST_COMPOSE"])
        let buildx = try #require(env["STUDIO_TEST_BUILDX"])
        let tools = docker.managedTools { try await engine.start(.standard) { _ in } } +
            docker.projectTools(directory: root, socket: engine.socket, compose: URL(filePath: compose), buildx: URL(filePath: buildx))
        @discardableResult
        func invoke(_ tool: String, _ args: [String: JSONValue] = [:]) async throws -> String {
            let item = try #require(tools.first { $0.spec.name == tool })
            let answer = try await item.call(.object(args))
            if answer.isError { throw EngineError(answer.content) }
            return answer.content
        }
        var container = false, network = false, volume = false, composed = false, built = false
        func clean() async throws {
            if composed { try await invoke("docker_compose", ["action": .string("down")]) }
            if container { try await api.removeContainer(name) }
            if network { try await invoke("docker_network", ["action": .string("remove"), "name": .string(name)]) }
            if volume { try await invoke("docker_volume", ["action": .string("remove"), "name": .string(name)]) }
            if built { try await api.removeImage(name) }
        }
        do {
            try await invoke("docker_engine_start")
            if try await !invoke("docker_images").contains("alpine:latest") { try await invoke("docker_pull", ["image": .string("alpine:latest")]) }
            try await invoke("docker_network", ["action": .string("create"), "name": .string(name)])
            network = true
            try await invoke("docker_volume", ["action": .string("create"), "name": .string(name)])
            volume = true
            try await invoke("docker_run", ["name": .string(name), "image": .string("alpine:latest"), "network": .string(name),
                                            "environment": .array([.string("TEST_FLAG=ok")]), "volumes": .array([.string(name + ":/data")]),
                                            "command": .array([.string("sleep"), .string("90")])])
            container = true
            #expect(try await invoke("docker_diagnose", ["container": .string(name)]).contains("running"))
            try await invoke("docker_exec", ["container": .string(name), "command": .string("test -d /data && test $TEST_FLAG = ok")])
            composed = true
            try await invoke("docker_compose", ["action": .string("up")])
            #expect(try await invoke("docker_compose", ["action": .string("ps")]).contains("demo"))
            try await invoke("docker_build", ["tag": .string(name)])
            built = true
            try await clean()
        } catch {
            try? await clean()
            if before == .stopped { try await engine.stop() }
            throw error
        }
        if before == .stopped { try await engine.stop() }
    }
}

extension DockerWorkflowTests {
    @Test func chatReceivesDockerStatusAndDeniesUnapprovedCreation() async throws {
        struct Chat: ModelBackend {
            func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
                let tools = request.tools.map(\.name)
                #expect(tools.contains("docker_engine_status") && tools.contains("docker_run"))
                let calls = [ToolCall(id: "1", name: "docker_engine_status", arguments: .object([:])),
                             ToolCall(id: "2", name: "docker_run", arguments: .object(["image": .string("demo")]))]
                let first = request.messages.count == 1
                let turn = ModelTurn(parts: first ? calls.map(MessagePart.toolCall) : [.text("Done")], stopReason: first ? .toolUse : .endTurn)
                return AsyncThrowingStream { stream in
                    stream.yield(.finished(turn))
                    stream.finish()
                }
            }
        }
        let transport = FakeDocker(["GET /version": (200, #"{"Version":"28"}"#)])
        let tools = DockerTools(api: DockerAPI(transport: transport)).managedTools(engineName: "Intel") { Issue.record("Unexpected start") }
        let runtime = AgentRuntime(backend: Chat(), tools: tools)
        let profile = AgentProfile(id: "test", displayName: "Test", systemPrompt: "Check Docker.", model: "test")
        var ready = false, denied = false
        for try await event in runtime.run(profile, messages: [.user("Run demo")]) {
            if case .toolFinished(let call, let result) = event, call.id == "1" { ready = result.content.contains("Intel") }
            if case .toolDenied(let call) = event, call.id == "2" { denied = true }
        }
        #expect(ready && denied)
        #expect(transport.asked.withLock { $0 } == ["GET /version"])
    }

    @Test func socketCancellationAndPullProgress() async throws {
        let path = "/tmp/studio-" + UUID().uuidString + ".sock"
        let server = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(server >= 0)
        defer { close(server); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0 && listen(server, 1) == 0)
        let events = AsyncStream<String>.makeStream()
        let client = Task {
            try await ToolProgress.$report.withValue({ events.continuation.yield($0) }) {
                try await DockerAPI(transport: UnixSocketTransport(socket: URL(filePath: path), timeout: 4)).pull("demo")
            }
        }
        defer { client.cancel() }
        var wait = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        try #require(poll(&wait, 1, 2000) == 1)
        let peer = accept(server, nil, nil)
        try #require(peer >= 0)
        defer { close(peer) }
        let response = "HTTP/1.1 200 OK\r\n\r\n{\"status\":\"Downloading\",\"id\":\"layer\"}\n"
        _ = response.withCString { write(peer, $0, response.utf8.count) }
        let finish = Task {
            try await Task.sleep(for: .seconds(2))
            events.continuation.finish()
        }
        defer { finish.cancel() }
        var iterator = events.stream.makeAsyncIterator()
        let line = await iterator.next()
        #expect(line == "layer Downloading\n")
        let start = ContinuousClock.now
        client.cancel()
        await #expect(throws: CancellationError.self) { try await client.value }
        #expect(ContinuousClock.now - start < .seconds(1))
    }
}
