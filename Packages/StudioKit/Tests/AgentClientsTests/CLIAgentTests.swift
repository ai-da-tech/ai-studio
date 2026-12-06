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
