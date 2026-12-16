import AgentKit
import Testing
@testable import Orchestration

@Suite struct AutomationTurnTests {
    @Test func aToolThatNeverWorkedLeavesTheAnswerToTheUser() {
        let trouble = AutomationTurn.trouble([
            (tool: "gitlab_whoami", state: .failed, output: "GitLab didn't accept the token: 401 Unauthorized.\nmore"),
            (tool: "read_file", state: .done, output: "…"),
        ])
        #expect(trouble == "gitlab_whoami failed: GitLab didn't accept the token: 401 Unauthorized.")
    }

    @Test func aToolThatWorkedOnASecondTryIsFine() {
        #expect(AutomationTurn.trouble([
            (tool: "gitlab_list_merge_requests", state: .failed, output: "Invalid arguments"),
            (tool: "gitlab_list_merge_requests", state: .done, output: "[]"),
        ]) == nil)
    }

    @Test func allWorkedOrNothingWasCalled() {
        #expect(AutomationTurn.trouble([]) == nil)
        #expect(AutomationTurn.trouble([(tool: "shell", state: .done, output: "ok")]) == nil)
    }

    @Test func severalFailuresAreCounted() {
        let trouble = AutomationTurn.trouble([
            (tool: "a", state: .failed, output: ""),
            (tool: "b", state: .failed, output: "down"),
            (tool: FlagForUserTool.name, state: .failed, output: "x"),
        ])
        #expect(trouble == "a failed (and 1 more)")
    }
}
