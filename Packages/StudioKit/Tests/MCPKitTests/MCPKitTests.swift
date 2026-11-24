import AgentKit
import Foundation
import MCP
@testable import MCPKit
import Store
import Testing

/// A server in this process, over the SDK's in-memory transport: an `add` tool that only reads and
/// a `drop_table` tool with no annotations.
private func connectedToTestServer() async throws -> MCPConnection {
    let server = Server(name: "Test", version: "1.0", capabilities: .init(tools: .init()))
    await server.withMethodHandler(ListTools.self) { _ in
        ListTools.Result(tools: [
            MCP.Tool(name: "add", description: "Adds two numbers", inputSchema: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]]],
                     annotations: .init(readOnlyHint: true)),
            MCP.Tool(name: "drop_table", description: "Drops a table", inputSchema: ["type": "object"]),
        ])
    }
    await server.withMethodHandler(CallTool.self) { request in
        guard request.name == "add", let a = request.arguments?["a"]?.intValue, let b = request.arguments?["b"]?.intValue else {
            return CallTool.Result(content: [.text(text: "bad call", annotations: nil, _meta: nil)], isError: true)
        }
        return CallTool.Result(content: [.text(text: "\(a + b)", annotations: nil, _meta: nil)])
    }
    let (clientSide, serverSide) = await InMemoryTransport.createConnectedPair()
    try await server.start(transport: serverSide)
    return try await MCPConnection(config: MCPServerConfig(name: "test", transport: .stdio(command: "x", args: [], env: [:])), transport: clientSide)
}

@Test func toolsAreListedAndCalled() async throws {
    let connection = try await connectedToTestServer()
    let tools = try await connection.tools()
    #expect(tools.map(\.name) == ["add", "drop_table"])
    let sum = try await connection.call("add", arguments: .object(["a": .number(2), "b": .number(3)]))
    #expect(sum == ToolResult("5"))
    let wrong = try await connection.call("add", arguments: .object([:]))
    #expect(wrong.isError)
}

@Test func serverToolsBecomeAgentToolsWithTheirRisk() async throws {
    let connection = try await connectedToTestServer()
    let tools = try await connection.tools()
    let add = MCPTool(tools[0], server: "calc", name: MCPTool.name(server: "calc", tool: "add"), connection: connection)
    #expect(add.spec.name == "calc_add")
    #expect(add.spec.description == "[calc] Adds two numbers")
    #expect(add.spec.risk == .read)
    #expect(try await add.call(.object(["a": .number(40), "b": .number(2)])) == ToolResult("42"))
    let drop = MCPTool(tools[1], server: "calc", name: "calc_drop_table", connection: connection)
    #expect(drop.spec.risk == .external)
}

@Test func risksFollowTheAnnotationsDefaults() {
    #expect(MCPTool.risk(of: .init(readOnlyHint: true)) == .read)
    #expect(MCPTool.risk(of: .init(readOnlyHint: false, openWorldHint: false)) == .write)
    #expect(MCPTool.risk(of: .init(readOnlyHint: false)) == .external)
    #expect(MCPTool.risk(of: nil) == .external)
}

@Test func toolNamesAreWhatModelAPIsAccept() {
    #expect(MCPTool.name(server: "my db", tool: "list.tables") == "my_db_list_tables")
    #expect(MCPTool.name(server: "Ж", tool: "query") == "__query")
    #expect(MCPTool.name(server: String(repeating: "s", count: 50), tool: String(repeating: "t", count: 50)).count == 64)
}

@Test func contentBecomesText() {
    let text = MCPValues.text(of: [
        .text(text: "rows: 3", annotations: nil, _meta: nil),
        .image(data: String(repeating: "A", count: 400), mimeType: "image/png", annotations: nil, _meta: nil),
        .resourceLink(uri: "file:///a.csv", name: "a.csv"),
    ])
    #expect(text == "rows: 3\n[image, image/png, 300 bytes]\n[a.csv: file:///a.csv]")
}

@Test func argumentsRoundTripBetweenValueKinds() throws {
    let json: JSONValue = .object(["n": .number(1.5), "s": .string("x"), "list": .array([.bool(true), .null])])
    #expect(try MCPValues.json(from: MCPValues.mcp(from: json)) == json)
}

@Test func aServerThatCannotStartSaysWhyAtOnce() async {
    let connection = MCPConnection(config: MCPServerConfig(name: "nope", transport: .stdio(command: "definitely-not-a-command-xyz", args: [], env: [:])))
    let started = ContinuousClock.now
    do {
        try await connection.connect(timeout: .seconds(30))
        Issue.record("A missing command can't connect")
    } catch {
        let reason = error.localizedDescription
        #expect(reason.contains("exited with code 127"))
        #expect(reason.contains("definitely-not-a-command-xyz"))
    }
    #expect(ContinuousClock.now - started < .seconds(5))
}

/// A real server from the user's machine, when `MCPKIT_LIVE_SERVER` names its command (and
/// `MCPKIT_LIVE_ARGS` its arguments, space-separated); skipped otherwise.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MCPKIT_LIVE_SERVER"] != nil))
func aRealServerConnectsAndListsTools() async throws {
    let environment = ProcessInfo.processInfo.environment
    let command = try #require(environment["MCPKIT_LIVE_SERVER"])
    let args = environment["MCPKIT_LIVE_ARGS"].map { $0.split(separator: " ").map(String.init) } ?? []
    let hub = MCPHub(servers: [MCPServerConfig(name: "live", transport: .stdio(command: command, args: args, env: [:]))], workingDirectory: nil)
    let tools = await hub.connect { _, _ in }
    await hub.stop()
    #expect(!tools.isEmpty)
    #expect(tools.allSatisfy { $0.spec.name.hasPrefix("live_") })
    print("live server tools: \(tools.count); first: \(tools.prefix(3).map(\.spec.name)); risks: \(Set(tools.map(\.spec.risk.rawValue)).sorted())")
}

@Test func homeIsExpandedInCommandsAndArguments() {
    #expect(MCPConnection.expand("~/bin/tool") == NSHomeDirectory() + "/bin/tool")
    #expect(MCPConnection.expand("--flag=~") == "--flag=~")
}
