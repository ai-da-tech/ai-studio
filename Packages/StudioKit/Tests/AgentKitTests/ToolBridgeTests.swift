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

@Test func aClientThatStopsWritingStillGetsAnswersAskedEarlier() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: "ais-test-\(UUID().uuidString.prefix(6)).sock").path(percentEncoded: false)
    let bridge = ToolBridge(socketPath: path)
    let token = try bridge.register(.init(
        tools: { [] },
        call: { _, _ in
            try? await Task.sleep(for: .milliseconds(200))
            return ToolResult("late")
        }
    ))
    _ = bridge.environment(token: token)
    // A raw client: the call goes in one write, the half-close comes later, in a read of its own.
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(socket >= 0)
    defer { close(socket) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (index, byte) in path.utf8.prefix(raw.count - 1).enumerated() { raw[index] = byte }
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    #expect(connected == 0)
    let request = Data(#"{"id":1,"token":"\#(token)","op":"call","name":"x","arguments":{}}"#.utf8) + Data("\n".utf8)
    _ = request.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
    try await Task.sleep(for: .milliseconds(50))
    shutdown(socket, SHUT_WR)
    var reply = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(socket, &chunk, chunk.count)
        if count <= 0 { break }
        reply.append(contentsOf: chunk[0..<count])
    }
    #expect(String(decoding: reply, as: UTF8.self).contains("late"))
    bridge.unregister(token)
}

/// A screenshot taken for Claude Code or Codex reaches them as a picture, whole — a megabyte of it in one answer.
@Test func picturesCrossTheBridgeWhole() async throws {
    let bridge = ToolBridge(socketPath: FileManager.default.temporaryDirectory.appending(path: "ais-test-\(UUID().uuidString.prefix(6)).sock").path(percentEncoded: false))
    let bytes = Data((0..<1_000_000).map { UInt8($0 % 251) })
    let token = try bridge.register(.init(
        tools: { [ToolSpec(name: "screenshot", description: "A screenshot.", risk: .read)] },
        call: { _, _ in ToolResult("The window.", images: [ImagePart(mediaType: "image/png", data: bytes)]) }
    ))
    let client = try #require(ToolBridgeClient(environment: bridge.environment(token: token)))
    let result = try await client.call("screenshot", arguments: .object([:]))
    #expect(result.content == "The window.")
    #expect(result.images == [ImagePart(mediaType: "image/png", data: bytes)])
    bridge.unregister(token)
    await client.close()
}

@Test(.timeLimit(.minutes(1))) func toolChangesAreBufferedAndDoNotConsumeCallReplies() async throws {
    let bridge = ToolBridge(socketPath: FileManager.default.temporaryDirectory.appending(path: "ais-test-\(UUID().uuidString.prefix(6)).sock").path(percentEncoded: false))
    let token = try bridge.register(.init(tools: { [] }, call: { _, _ in ToolResult("ok") }))
    defer { bridge.unregister(token) }
    let client = try #require(ToolBridgeClient(environment: bridge.environment(token: token)))
    _ = try await client.tools(watch: true)
    bridge.toolsChanged(token)
    let reply = try await client.call("check", arguments: .object([:]))
    #expect(reply.content == "ok")
    var changes = client.toolChanges.makeAsyncIterator()
    let update: Void? = await changes.next()
    #expect(update != nil)
    await client.close()
    let end: Void? = await changes.next()
    #expect(end == nil)
}
