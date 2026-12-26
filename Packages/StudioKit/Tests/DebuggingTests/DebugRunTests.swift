@testable import Debugging
import Environments
import Testing

@Suite @MainActor struct DebugRunTests {
    @Test func reconnectIsOptInAndLimitedToSandboxLoopbackAttach() {
        let sandbox = SandboxHost(name: "test")
        let config = DebugConfiguration(name: "Probe", type: "go", request: "attach",
                                        arguments: .object(["mode": .string("remote"), "port": .number(40000)]), workspace: "/tmp")
        #expect(!DebugRun(configuration: config, name: "Probe").reconnectOnLoss)
        #expect(DebugRun.supportsReconnect(config, on: sandbox))
        #expect(!DebugRun.supportsReconnect(config, on: LocalHost()))
        let external = DebugConfiguration(name: "Peer", type: "python", request: "attach",
                                          arguments: .object(["host": .string("server"), "port": .number(5678)]), workspace: "/tmp")
        #expect(!DebugRun.supportsReconnect(external, on: sandbox))
        let launch = DebugConfiguration(name: "Launch", type: "go", request: "launch", arguments: config.arguments, workspace: "/tmp")
        #expect(!DebugRun.supportsReconnect(launch, on: sandbox))
    }

    @Test func publishedPortIdentifiesOneTCPService() throws {
        let id = String(repeating: "a", count: 64)
        let listing = "\(id)|probe|example:v1||||127.0.0.1:12345->5000/udp, 0.0.0.0:12346->40000/tcp"
        let service = try #require(SandboxDebugPort.match(listing, port: 12346))
        #expect(service.container == id && service.service == 40000)
        #expect(SandboxDebugPort.match(listing, port: 12345) == nil)
        #expect(SandboxDebugPort.match(listing, port: 2346) == nil)
        #expect(SandboxDebugPort.match("invalid 127.0.0.1:12346->40000/tcp", port: 12346) == nil)
    }

    @Test func replacementMustBeUniqueAndMatchServiceAndReplica() throws {
        let first = String(repeating: "a", count: 64)
        let second = String(repeating: "b", count: 64)
        let row = "\(first)|api-1|api:v1|workspace|api|1|127.0.0.1:31234->40000/tcp"
        let target = try #require(SandboxDebugPort.match(row, port: 31234))
        let next = "\(second)|api-1|api:v2|workspace|api|1|127.0.0.1:32456->40000/tcp"
        #expect(target.publishedPort(in: next) == 32456)
        #expect(target.publishedPort(in: next + "\n" + next) == nil)
        for (old, new) in [("workspace", "other"), ("|api|", "|web|"), ("|1|", "|2|"), ("40000", "5678"), ("127.0.0.1", "0.0.0.0")] {
            #expect(target.publishedPort(in: next.replacingOccurrences(of: old, with: new)) == nil)
        }
        let plain = "\(first)|one|debug:v1||||127.0.0.1:31234->40000/tcp"
        let standalone = try #require(SandboxDebugPort.match(plain, port: 31234))
        let replacement = plain.replacingOccurrences(of: first, with: second)
        #expect(standalone.publishedPort(in: replacement) == 31234)
        #expect(standalone.publishedPort(in: replacement.replacingOccurrences(of: "one", with: "two")) == nil)
        #expect(standalone.publishedPort(in: replacement.replacingOccurrences(of: "v1", with: "v2")) == nil)
    }

    @Test func startupFailureIsVisibleInTheAgentSnapshot() async {
        let run = DebugRun(configuration: nil, name: "test")
        #expect(run.isLive && !run.isStopped)
        run.fail("source unavailable")
        let snapshot = await run.agentSnapshot()
        #expect(!run.isLive && !run.isStopped)
        #expect(snapshot.status.state == .failed("source unavailable"))
        #expect(snapshot.console.contains("source unavailable"))
    }
}
