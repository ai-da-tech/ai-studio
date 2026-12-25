import Testing
@testable import AgentKit

@Suite struct ToolLoadingTests {
    @Test func mcpPreferenceUsesTheCatalogWithoutProbing() {
        let local = ToolLoading.preference(external: false)
        let external = ToolLoading.preference(external: true)
        #expect(local.contains("load_tools"))
        #expect(!external.contains("load_tools"))
        #expect(external.contains("deferred tools"))
        for rule in [local, external] {
            #expect(rule.contains("project MCP tools first"))
            #expect(rule.contains("explicit browser requests, visual checks"))
            #expect(rule.contains("Never probe services"))
            #expect(rule.contains("denials"))
        }
    }

    @Test func preferenceChangesReachExistingSessionsOnlyOnce() {
        let on = ToolLoading.preference(external: true)
        #expect(ToolLoading.preferenceUpdate(enabled: true, previous: nil, resumed: false) == on)
        #expect(ToolLoading.preferenceUpdate(enabled: true, previous: nil, resumed: true) == on)
        #expect(ToolLoading.preferenceUpdate(enabled: true, previous: true, resumed: true) == nil)
        #expect(ToolLoading.preferenceUpdate(enabled: false, previous: true, resumed: true)?.contains("now off") == true)
        #expect(ToolLoading.preferenceUpdate(enabled: false, previous: nil, resumed: true)?.contains("permissions still apply") == true)
        #expect(ToolLoading.preferenceUpdate(enabled: false, previous: nil, resumed: false) == nil)
        #expect(ToolLoading.preferenceUpdate(enabled: false, previous: false, resumed: true) == nil)
        #expect(ToolLoading.preferenceUpdate(enabled: true, previous: false, resumed: true) == on)
    }

    @Test func largeGitHubCatalogShowsBoundedExamplesFromVisibleTools() {
        let names = (0..<51).map { "github_get_issue_\($0)" }
        let hint = ToolLoading.catalogHint(names, preferMCP: true)
        #expect(hint.contains("51 tools"))
        #expect(hint.contains("github_get_issue_0"))
        #expect(hint == ToolLoading.catalogHint(names.reversed(), preferMCP: true))
        #expect(hint.count < 150)
        #expect(!ToolLoading.catalogHint(names, preferMCP: false).contains("github_get"))
        let allowed = names.map { Server($0, size: 600) }
        let listing = ToolLoading.specs(allowed, conversation: [])
        #expect(listing.first?.name == "load_tools")
        #expect(listing.first?.description.contains("github_get_issue_42") == true)
        #expect(!hint.contains("delete_issue"))
        #expect(listing.first?.description.contains("delete_issue") == false)
    }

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

    @Test func theBridgeListIsShortUntilToolsAreLoadedAndStaysTheSameBytes() {
        let tools: [any Tool] = [Own()] + (0..<270).map { Server("github_tool_\($0)", size: 1_500) }
        var loading = BridgeLoading()
        let full = tools.map(\.spec)
        let before = ToolLoading.size(full)
        let idle = ToolLoading.bridged(tools, loading: loading)
        #expect(idle.map(\.name) == ["read_file", "load_tools"])
        // Same bytes while nothing is loaded, for the program's prompt cache.
        #expect(idle == ToolLoading.bridged(tools, loading: loading))
        let after = ToolLoading.size(idle)
        // The list the program reads every step shrinks to a fraction: far fewer tokens than the full 270 tools.
        #expect(after * 4 < before)
        print("bridge tool list tokens: \(before) -> \(after)")
        let added = loading.use(["github_tool_7"])
        #expect(added)
        #expect(ToolLoading.bridged(tools, loading: loading).map(\.name) == ["read_file", "load_tools", "github_tool_7"])
        #expect(ToolLoading.defers(tools))
    }

    @Test func fewBridgeToolsAreAllSent() {
        let tools: [any Tool] = [Own(), Server("a", size: 100), Server("b", size: 100)]
        #expect(ToolLoading.bridged(tools, loading: BridgeLoading()).map(\.name) == ["read_file", "a", "b"])
        #expect(!ToolLoading.defers(tools))
    }

    @Test func aBridgeToolStaysLoadedForSevenTurnsAfterItsLastUse() {
        var loading = BridgeLoading()
        let first = loading.use(["x"])
        let again = loading.use(["x"])
        #expect(first && !again)
        for _ in 0..<7 { let changed = loading.beginTurn(); #expect(!changed) }
        #expect(loading.names == ["x"])
        let expired = loading.beginTurn()
        #expect(expired)
        #expect(loading.names.isEmpty)
        // A use refreshes it.
        _ = loading.use(["y"])
        for _ in 0..<5 { _ = loading.beginTurn() }
        _ = loading.use(["y"])
        for _ in 0..<7 { let changed = loading.beginTurn(); #expect(!changed) }
        #expect(loading.names == ["y"])
    }

    @Test func onlyProgramsThatRefetchTheListGetDeferredTools() {
        #expect(ToolLoading.refetchesOnListChange(program: "claude"))
        #expect(ToolLoading.refetchesOnListChange(program: "claude-acp"))
        #expect(!ToolLoading.refetchesOnListChange(program: "codex"))
        #expect(!ToolLoading.refetchesOnListChange(program: "codex-acp"))
        #expect(!ToolLoading.refetchesOnListChange(program: nil))
    }
}
