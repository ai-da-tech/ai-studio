import Testing
@testable import AgentKit

@Suite struct ToolLoadingTests {
    @Test func serviceInstructionsDoNotRequestStartupChecks() {
        #expect(!ToolLoading.serviceScope.contains("docker_engine_status"))
        #expect(ToolLoading.serviceScope.contains("Never probe"))
        #expect(ToolLoading.isService(server: "", tool: "docker_engine_status"))
        #expect(ToolLoading.isService(server: "Production K8s", tool: "list_pods"))
        #expect(ToolLoading.isService(server: "project", tool: "postgres_query"))
        #expect(!ToolLoading.isService(server: "github", tool: "github_get_latest_release"))
        #expect(!ToolLoading.isService(server: "", tool: "run_configuration"))
    }

    @Test func idleSchemasCanBeLoadedAgain() {
        let tools = [Server("old", size: 15_000)]
        let call = ToolCall(id: "1", name: "old", arguments: .object([:]))
        let used = ModelMessage(role: .assistant, parts: [.toolCall(call)])
        let history = [used] + Array(repeating: ModelMessage.user("next"), count: 8)
        #expect(ToolLoading.specs(tools, conversation: history).map(\.name) == ["load_tools"])
        // All schemas are active. A discovery catalog would only duplicate them.
        #expect(ToolLoading.specs(tools, conversation: history + [used]).map(\.name) == ["old"])
    }

    /// An MCP-like tool with a schema of some `size` bytes.
    struct Server: Tool {
        let spec: ToolSpec
        init(_ name: String, size: Int) {
            spec = ToolSpec(name: name, description: "[github] \(name) does its part.\nMore detail.",
                            inputSchema: .object(["description": .string(String(repeating: "s", count: size))]), risk: .read)
        }
        func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("ok") }
        var deferrable: Bool { true }
    }

    struct Own: Tool {
        let spec = ToolSpec(name: "read_file", description: "Read a file.", risk: .read)
        func call(_ arguments: JSONValue) async throws -> ToolResult { ToolResult("ok") }
    }

    @Test func fewServerToolsGoAsTheyAre() {
        let tools: [any Tool] = [Own(), Server("issue_read", size: 300), Server("list_issues", size: 300)]
        #expect(ToolLoading.specs(tools, conversation: []).map(\.name) == ["read_file", "issue_read", "list_issues"])
    }

    @Test func manyAreListedAndSentOnceLoaded() {
        let tools: [any Tool] = [Own()] + (0..<20).map { Server("tool_\($0)", size: 3_000) }
        let before = ToolLoading.specs(tools, conversation: [.user("Hi")])
        #expect(before.map(\.name) == ["read_file", "load_tools"])
        // Each tool listed with the first line of its description.
        #expect(before[1].description.contains("- tool_7: [github] tool_7 does its part."))
        #expect(!before[1].description.contains("More detail."))

        let load = ToolCall(id: "1", name: "load_tools", arguments: .object(["names": .array([.string("tool_3"), .string("tool_12")])]))
        let used = ToolCall(id: "2", name: "tool_5", arguments: .object([:]))
        let conversation: [ModelMessage] = [.user("Hi"), ModelMessage(role: .assistant, parts: [.toolCall(load), .toolCall(used)])]
        // In the tools' own order, after load_tools: the same bytes whatever order they were loaded in.
        #expect(ToolLoading.specs(tools, conversation: conversation).map(\.name) == ["read_file", "load_tools", "tool_3", "tool_5", "tool_12"])
    }

    @Test func toolsLoadedStayLoadedAfterASummary() {
        let tools: [any Tool] = [Own()] + (0..<20).map { Server("tool_\($0)", size: 3_000) }
        let load = ToolCall(id: "1", name: "load_tools", arguments: .object(["names": .array([.string("tool_3")])]))
        let folded: [ModelMessage] = [.user("Hi"), ModelMessage(role: .assistant, parts: [.toolCall(load)])]
        let line = try! #require(ToolLoading.keptLine(for: folded))
        let summed: [ModelMessage] = [.user(ContextBudget.summaryHeading + "\n\n- Did things.\n\n" + line), .user("Go on")]
        #expect(ToolLoading.specs(tools, conversation: summed).map(\.name) == ["read_file", "load_tools", "tool_3"])
        #expect(ToolLoading.keptLine(for: [.user("Hi")]) == nil)
    }

    @Test func loadingSaysWhatItLoadedOrWhatIsUnknown() {
        let tools: [any Tool] = [Own(), Server("issue_read", size: 10)]
        #expect(ToolLoading.result(.object(["names": .array([.string("issue_read")])]), among: tools).content.hasPrefix("Loaded: issue_read."))
        #expect(ToolLoading.result(.object(["names": .array([.string("read_file")])]), among: tools).isError)
        #expect(ToolLoading.result(.object([:]), among: tools).isError)
    }
}
