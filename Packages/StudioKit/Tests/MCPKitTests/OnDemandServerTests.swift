import AgentKit
import Foundation
import MCP
@testable import MCPKit
import Store
import Testing

private actor Counter {
    var starts = 0
    var stops = 0
    var statuses: [MCPHub.Status] = []
    func started() { starts += 1 }
    func stopped() { stops += 1 }
    func heard(_ status: MCPHub.Status) { statuses.append(status) }
}

/// A server in this process with an `add` tool, started anew each time `make` is called.
private func testServer() async throws -> MCPConnection {
    let server = Server(name: "Test", version: "1.0", capabilities: .init(tools: .init()))
    await server.withMethodHandler(ListTools.self) { _ in
        ListTools.Result(tools: [MCP.Tool(name: "add", description: "Adds", inputSchema: ["type": "object"], annotations: .init(readOnlyHint: true))])
    }
    await server.withMethodHandler(CallTool.self) { request in
        let a = request.arguments?["a"]?.intValue ?? 0, b = request.arguments?["b"]?.intValue ?? 0
        return CallTool.Result(content: [.text(text: "\(a + b)", annotations: nil, _meta: nil)])
    }
    let (clientSide, serverSide) = await InMemoryTransport.createConnectedPair()
    try await server.start(transport: serverSide)
    return try await MCPConnection(config: MCPServerConfig(name: "xcode", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:])), transport: clientSide)
}

private func onDemand(_ counter: Counter, cache: URL, idle: Duration = .seconds(60)) -> OnDemandServer {
    OnDemandServer(config: MCPServerConfig(name: "xcode", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:])),
                   cache: cache, idle: idle,
                   hooks: .init(willStart: { await counter.started() }, didStop: { await counter.stopped() }),
                   report: { status in Task { await counter.heard(status) } }) { try await testServer() }
}

/// Xcode's bridge runs only for its calls (the user, 2026-12-17: "called — it appears; done — it goes"): its tools
/// are known from the last start, a call starts it, and it stops when released or idle.
@Test func aServerOnDemandRunsOnlyForItsCalls() async throws {
    let cache = FileManager.default.temporaryDirectory.appending(path: "on-demand-\(UUID().uuidString)/tools.json")
    defer { try? FileManager.default.removeItem(at: cache.deletingLastPathComponent()) }
    let counter = Counter()

    // Never started before: started to learn its tools, and stopped at once.
    let first = onDemand(counter, cache: cache)
    #expect(try await first.tools().map(\.name) == ["add"])
    #expect(await first.isRunning == false)
    #expect(await counter.starts == 1)
    #expect(await counter.stops == 1)

    // Its tools kept: known without starting it.
    let server = onDemand(counter, cache: cache, idle: .milliseconds(200))
    #expect(try await server.tools().map(\.name) == ["add"])
    #expect(await counter.starts == 1)

    // A call starts it; released, it stops.
    #expect(try await server.call("add", arguments: .object(["a": .number(2), "b": .number(3)])) == ToolResult("5"))
    #expect(await server.isRunning)
    #expect(await counter.starts == 2)
    await server.release()
    #expect(await server.isRunning == false)
    #expect(await counter.stops == 2)

    // Left alone after a call, it stops by itself.
    _ = try await server.call("add", arguments: .object(["a": .number(1), "b": .number(1)]))
    #expect(await server.isRunning)
    try await Task.sleep(for: .milliseconds(600))
    #expect(await server.isRunning == false)
    #expect(await counter.stops == 3)
}

@Test func onlyXcodesBridgeStartsOnDemand() {
    #expect(MCPHub.startsOnDemand(MCPServerConfig(name: "x", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:]))))
    #expect(!MCPHub.startsOnDemand(MCPServerConfig(name: "k", transport: .stdio(command: "k8s-mcp", args: ["stdio"], env: [:]))))
    let file = OnDemandServer.cacheFile(for: MCPServerConfig(name: "x", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:])))
    #expect(file?.lastPathComponent == "-usr-bin-xcrun-mcpbridge.json")
}

@Test(.timeLimit(.minutes(1))) func stoppingDuringStartupPreventsLateCalls() async throws {
    let entered = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()
    let counter = Counter()
    let server = OnDemandServer(
        config: MCPServerConfig(name: "test", transport: .stdio(command: "test", args: [], env: [:])),
        cache: nil,
        hooks: .init(willStart: {
            entered.continuation.finish()
            for await _ in resume.stream {}
        }, didStop: { await counter.stopped() })
    ) {
        await counter.started()
        return try await testServer()
    }
    let pending = Task { try await server.call("add", arguments: .object([:])) }
    for await _ in entered.stream {}
    await server.stop()
    resume.continuation.finish()
    await #expect(throws: CancellationError.self) { try await pending.value }
    #expect(await counter.starts == 0)
    #expect(await counter.stops == 1)
    #expect(await server.isRunning == false)
    #expect(try await server.call("add", arguments: .object([:])) == ToolResult("0"))
    await server.stop()
    #expect(await counter.starts == 1)
    #expect(await counter.stops == 2)
}
