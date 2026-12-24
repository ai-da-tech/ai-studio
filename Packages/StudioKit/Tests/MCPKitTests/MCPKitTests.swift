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
        if request.name == "jira_download_attachments", request.arguments?.count == 1, request.arguments?["issue_key"]?.stringValue == "RD-559" {
            return CallTool.Result(content: [
                .text(text: #"{"downloaded":3}"#, annotations: nil, _meta: nil),
                .resource(resource: .binary(Data("<xml>Привет</xml>".utf8), uri: "attachment:///1/test.xml", mimeType: "application/xml")),
                .resource(resource: .binary(Data([0, 1, 255]), uri: "attachment:///2/test.bin")),
                .resource(resource: .text("a,b", uri: "attachment:///3/test.csv")),
            ])
        }
        guard request.name == "add", let a = request.arguments?["a"]?.intValue, let b = request.arguments?["b"]?.intValue else {
            return CallTool.Result(content: [.text(text: "bad call", annotations: nil, _meta: nil)], isError: true)
        }
        return CallTool.Result(content: [.text(text: "\(a + b)", annotations: nil, _meta: nil)])
    }
    let (clientSide, serverSide) = await InMemoryTransport.createConnectedPair()
    try await server.start(transport: serverSide)
    return try await MCPConnection(config: MCPServerConfig(name: "test", transport: .stdio(command: "x", args: [], env: [:])), transport: clientSide)
}

@Test func jiraAttachmentToolReadsEmbeddedFilesAndKeepsLocalOptionsOffTheWire() async throws {
    let connection = try await connectedToTestServer()
    let info = MCP.Tool(name: "jira_download_attachments", description: "Attachments", inputSchema: ["type": "object", "properties": ["issue_key": ["type": "string"]]], annotations: .init(readOnlyHint: true))
    let tool = MCPTool(info, server: "jira", name: "jira_download_attachments", connection: connection)
    #expect(tool.spec.risk == .read)
    #expect(tool.spec.inputSchema.objectValue?["properties"]?.objectValue?["attachment_uri"] != nil)
    var args: [String: JSONValue] = ["issue_key": .string("RD-559")]
    let result = try await tool.call(.object(args))
    #expect(result.content.contains("<xml>Привет</xml>"))
    #expect(result.content.contains("a,b"))
    #expect(!result.content.contains("AAH/"))
    let files = try await connection.files(info.name, arguments: .object(args))
    #expect(files.map(\.name) == ["test.xml", "test.bin", "test.csv"])
    #expect(files.last?.data == Data("a,b".utf8))
    args["attachment_uri"] = .string("attachment:///2/test.bin")
    let binary = try await tool.call(.object(args))
    #expect(binary.content.hasSuffix("AAH/"))
    args["attachment_uri"] = .string("attachment:///1/test.xml")
    args["attachment_offset"] = .number(5)
    #expect(try await tool.call(.object(args)).content.hasSuffix("Привет</xml>"))
    args["attachment_uri"] = .string("file:///private/missing")
    #expect(try await tool.call(.object(args)).isError)
}

@Test func longUTF16XMLHasAContinuation() throws {
    let xml = String(repeating: "я", count: 60_000) + "</end>"
    let data = try #require(xml.data(using: .utf16))
    let uri = "attachment:///4/long.xml"
    let parts: [MCP.Tool.Content] = [.resource(resource: .binary(data, uri: uri))]
    let first = MCPValues.attachments(parts, uri: uri, offset: 0)
    let match = try #require(first.content.firstMatch(of: /attachment_offset=(\d+)/))
    let offset = try #require(Int(match.1))
    #expect(offset > 0 && first.content.count < 50_000)
    #expect(MCPValues.attachments(parts, uri: uri, offset: offset).content.hasSuffix(xml.dropFirst(offset)))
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

@Test func xcodesBridgeReadsWithoutAsking() {
    let bridge = MCPServerConfig(name: "xcode", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:]))
    let other = MCPServerConfig(name: "x", transport: .stdio(command: "other-mcp", args: [], env: [:]))
    #expect(MCPTool.readsOnly("XcodeRead", on: bridge) && MCPTool.readsOnly("XcodeGrep", on: bridge))
    #expect(!MCPTool.readsOnly("BuildProject", on: bridge) && !MCPTool.readsOnly("XcodeWrite", on: bridge))
    #expect(!MCPTool.readsOnly("XcodeRead", on: other))
}

/// Against the open Xcode, through Apple's bridge: `STUDIO_XCODE_LIVE=<.xcodeproj or .xcworkspace>` with Xcode open.
/// Lists the tools, checks that reading ones don't ask, opens the project there — which, the first time, has Xcode ask
/// the user to let the agent in — and lists the open workspaces. Nothing that builds or changes.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_XCODE_LIVE"] != nil))
func xcodesOwnServerAnswers() async throws {
    let hub = MCPHub(servers: [MCPServerConfig(name: "xcode", transport: .stdio(command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:]))], workingDirectory: nil)
    let tools = await hub.connect { _, _ in }
    defer { Task { await hub.stop() } }
    #expect(tools.count > 20)
    #expect(tools.first { $0.spec.name == "xcode_XcodeRead" }?.spec.risk == .read)
    #expect(tools.first { $0.spec.name == "xcode_BuildProject" }?.spec.risk != .read)
    let project = ProcessInfo.processInfo.environment["STUDIO_XCODE_LIVE"] ?? ""
    let open = try #require(tools.first { $0.spec.name == "xcode_XcodeOpenWorkspace" })
    let opened = try await open.call(.object(["path": .string(project)]))
    print("opened:", opened.content.prefix(400))
    let list = try #require(tools.first { $0.spec.name == "xcode_XcodeListWorkspaces" })
    let result = try await list.call(.object([:]))
    print("workspaces:", result.content.prefix(400))
    #expect(!result.isError && result.content.contains(URL(filePath: project).deletingPathExtension().lastPathComponent))
    await hub.stop()
}

/// GitHub's hosted server, once it is asked for Actions, lists tools that only read next to one that triggers, re-runs
/// and cancels runs: the permission gate must ask for that one, and not for the others.
@Test func gitHubActionsToolsAreGatedByTheirAnnotations() {
    let reading = Tool.Annotations(title: "List workflow runs", readOnlyHint: true)
    #expect(MCPTool.risk(of: reading) == .read)
    // actions_run_trigger: run_workflow, rerun_workflow_run, rerun_failed_jobs, cancel_workflow_run, delete_workflow_run_logs.
    #expect(MCPTool.risk(of: .init(title: "Trigger GitHub Actions workflow actions", readOnlyHint: false, destructiveHint: true)) == .external)
    #expect(MCPTool.risk(of: .init(readOnlyHint: false)) == .external)
    // Without any annotation a tool is taken to change things.
    #expect(MCPTool.risk(of: .init()) == .external)
}

@Suite struct MCPResultCompactionTests {
    @Test func prettyJSONBecomesOneSortedLine() {
        let pretty = "{\n  \"b\": [1, 2, 3],\n  \"a\": \"" + String(repeating: "x", count: 220) + "\"\n}"
        let compact = MCPValues.compactJSON(pretty)
        #expect(!compact.contains("\n"))
        #expect(compact.hasPrefix("{\"a\":"))
        #expect(MCPValues.compactJSON("plain\ntext") == "plain\ntext")
    }

    @Test func longTextKeepsItsBeginningAndEnd() {
        let text = "START" + String(repeating: "x", count: 10_000) + "END"
        let clipped = MCPValues.clip(text, limit: 1_000)
        #expect(clipped.hasPrefix("START"))
        #expect(clipped.hasSuffix("END"))
        #expect(clipped.contains("characters cut by AI Studio"))
        #expect(MCPValues.clip("short", limit: 1_000) == "short")
    }
}
