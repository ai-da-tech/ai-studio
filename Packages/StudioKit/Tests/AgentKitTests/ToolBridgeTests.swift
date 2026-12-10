import Foundation
import Testing
@testable import AgentKit

@Test func anAgentsMCPServerReachesTheConversationsTools() async throws {
    let bridge = ToolBridge(socketPath: FileManager.default.temporaryDirectory.appending(path: "ais-test-\(UUID().uuidString.prefix(6)).sock").path(percentEncoded: false))
    let token = try bridge.register(.init(
        tools: { [ToolSpec(name: "create_task", description: "Adds a task.", risk: .write)] },
        call: { name, arguments in ToolResult("\(name): \(arguments["title"]?.stringValue ?? "")") }
    ))
    let client = try #require(ToolBridgeClient(environment: bridge.environment(token: token)))
    #expect(try await client.tools().map(\.name) == ["create_task"])
    let result = try await client.call("create_task", arguments: .object(["title": .string("Ship it")]))
    #expect(result.content == "create_task: Ship it" && !result.isError)
    let again = try await client.call("create_task", arguments: .object(["title": .string("Twice")]))
    #expect(again.content == "create_task: Twice")
    // Only this user may open it.
    let mode = try FileManager.default.attributesOfItem(atPath: bridge.socketPath)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    bridge.unregister(token)
    #expect(try await client.call("create_task", arguments: .object([:])).isError)
    await client.close()
}
