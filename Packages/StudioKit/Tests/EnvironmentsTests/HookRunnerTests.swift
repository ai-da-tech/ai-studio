import AgentKit
import Foundation
import Store
import Testing
@testable import Environments

@Suite struct HookRunnerTests {
    let call = ToolCall(id: "1", name: "write_file", arguments: .object(["path": .string("a.swift")]))

    @Test func aHookBeforeACallMayStopIt() async throws {
        let folder = FileManager.default.temporaryDirectory.path(percentEncoded: false)
        let runner = try #require(HookRunner(hooks: [
            ToolHook(event: .beforeTool, tools: "shell", command: "exit 2"),
            ToolHook(event: .beforeTool, tools: "write_file|edit_file", command: #"grep -q '"a.swift"' && { echo "Not a.swift, it is generated."; exit 2; }; exit 0"#),
        ], host: LocalHost(), folder: folder))
        #expect(await runner.before(call) == "Not a.swift, it is generated.")
        #expect(await runner.before(ToolCall(id: "2", name: "write_file", arguments: .object(["path": .string("b.swift")]))) == nil)
        #expect(await runner.before(ToolCall(id: "3", name: "read_file", arguments: .object([:]))) == nil)
    }

    @Test func aHookAfterACallAddsWhatItSays() async throws {
        let runner = try #require(HookRunner(hooks: [
            ToolHook(event: .afterTool, tools: "*", command: #"grep -o '"content":"[a-z]*"'"#),
            ToolHook(event: .afterTool, tools: "write_file", command: "echo lint: 1 warning; exit 1"),
            ToolHook(event: .afterTool, tools: "write_file", command: "true"),
        ], host: LocalHost(), folder: "/"))
        let result = await runner.after(call, result: ToolResult("written"))
        #expect(result.content.hasPrefix("written\n\nAfter this call, hooks the user set said:\n"))
        #expect(result.content.contains(#""content":"written""#))
        #expect(result.content.contains("`echo lint: 1 warning; exit 1` ended with status 1:\nlint: 1 warning"))
        #expect(!result.content.contains("`true`"))
        #expect(HookRunner(hooks: [ToolHook(event: .afterTool, tools: "*", command: "x", isEnabled: false)], host: LocalHost(), folder: "/") == nil)
    }

    @Test func aHookIsStoppedAtItsOwnTimeout() async throws {
        #expect(ToolHook(event: .afterTool, tools: "*", command: "x").runsAtMost == ToolHook.defaultTimeout)
        let runner = try #require(HookRunner(hooks: [
            ToolHook(event: .beforeTool, tools: "*", command: "sleep 20; exit 2", timeout: 1),
        ], host: LocalHost(), folder: "/"))
        let started = ContinuousClock.now
        // Stopped, it fails without saying no: the call goes ahead.
        #expect(await runner.before(call) == nil)
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func hooksSavedBeforeTimeoutsReadWithout() throws {
        let saved = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","event":"afterTool","tools":"*","command":"true","isEnabled":true}"#
        let hook = try JSONDecoder().decode(ToolHook.self, from: Data(saved.utf8))
        #expect(hook.timeout == nil && hook.runsAtMost == 120)
    }
}
