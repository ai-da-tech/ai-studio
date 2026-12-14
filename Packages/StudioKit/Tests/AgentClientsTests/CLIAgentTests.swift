@testable import AgentClients
import Testing

@Suite struct CLIAgentTests {
    /// Each comes with an sbx kit of its name; the ones over ACP start in its own ACP mode, and those sbx logs in
    /// have a service, the rest log in their own way.
    @Test func kitsProgramsAndLogins() {
        #expect(CLIAgent.allCases.map(\.kit) == ["claude", "codex", "copilot", "opencode", "kiro", "cursor"])
        #expect(CLIAgent.allCases.filter { $0.acpCommand(freely: true) != nil } == [.copilot, .opencode, .kiro, .cursor])
        #expect(CLIAgent.kiro.program == "kiro-cli" && CLIAgent.cursor.program == "cursor-agent")
        #expect(CLIAgent.copilot.acpCommand(freely: true) == "copilot --acp --allow-all")
        #expect(CLIAgent.copilot.acpCommand(freely: false) == "copilot --acp")
        #expect(CLIAgent.cursor.acpCommand(freely: false) == "cursor-agent acp")
        #expect(CLIAgent.allCases.map(\.service) == ["anthropic", "openai", "copilot", nil, nil, "cursor"])
    }
}

@Test func claudeCodeLooksToolsUpAndRunsSubagentsOnTheModelSet() {
    let plain = ClaudeCodeSession.environment(token: nil, subagentModel: nil)
    #expect(plain.map(\.key) == ["ENABLE_TOOL_SEARCH"])
    let full = ClaudeCodeSession.environment(token: "placeholder", subagentModel: "sonnet")
    #expect(full.map(\.key) == ["ENABLE_TOOL_SEARCH", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_SUBAGENT_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE"])
    // Something that isn't a model's name stays out of the command line.
    #expect(!ClaudeCodeSession.environment(token: nil, subagentModel: "x; rm -rf /").contains { $0.key == "CLAUDE_CODE_SUBAGENT_MODEL" })
}
