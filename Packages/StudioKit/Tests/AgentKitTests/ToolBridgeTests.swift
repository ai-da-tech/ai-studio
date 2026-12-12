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

@Test func overlappingCallsEachGetTheirOwnAnswer() async throws {
    let bridge = ToolBridge(socketPath: FileManager.default.temporaryDirectory.appending(path: "ais-test-\(UUID().uuidString.prefix(6)).sock").path(percentEncoded: false))
    let token = try bridge.register(.init(
        tools: { [ToolSpec(name: "wait", description: "Waits.", risk: .read)] },
        call: { _, arguments in
            // The first asked answers last: a slow call must not hold up or take a quick one's answer.
            let ms = arguments["ms"]?.intValue ?? 0
            try? await Task.sleep(for: .milliseconds(ms))
            return ToolResult("waited \(ms)")
        }
    ))
    let client = try #require(ToolBridgeClient(environment: bridge.environment(token: token)))
    let started = ContinuousClock.now
    async let slow = client.call("wait", arguments: .object(["ms": .number(300)]))
    async let quick = client.call("wait", arguments: .object(["ms": .number(10)]))
    async let list = client.tools()
    let answers = try await (slow.content, quick.content, list.map(\.name))
    #expect(answers.0 == "waited 300" && answers.1 == "waited 10" && answers.2 == ["wait"])
    // Answered together, not one after another.
    #expect(ContinuousClock.now - started < .milliseconds(600))
    bridge.unregister(token)
    await client.close()
}
