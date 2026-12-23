import AgentKit
import Foundation
import Store
import Testing
@testable import Orchestration

@Suite struct AutomationTurnTests {
    @Test func reportComesFromTheFreshFileAndNeverFromAnAgentProvidedPath() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "weekly.md")
        try "Return `report-<YYYY-MM-DD>.md` in full".write(to: file, atomically: true, encoding: .utf8)
        var automation = Automation(name: "Weekly", trigger: .shortcut, projectID: UUID(), agentID: "devops", prompt: "")
        automation.files = [file.path]
        let request = try AutomationTurn.prepare(automation, now: .now)
        let report = try #require(request.report)
        #expect(request.question.contains("[[automation-report]]"))
        let body = String(repeating: "| Подробности | 42 |\n", count: 2_000)
        try body.write(to: report, atomically: true, encoding: .utf8)
        let marker = "[[automation-report]]"
        #expect(try AutomationTurn.completedAnswer(marker, report: report, since: .distantPast) == body)
        #expect(try AutomationTurn.completedAnswer(marker + "\nNote", report: report, since: .distantPast) == body + "\n\nNote")
        #expect(try AutomationTurn.completedAnswer("Other", report: report, since: .distantPast) == "Other")
        #expect(throws: (any Error).self) { try AutomationTurn.completedAnswer(marker, report: report, since: .distantFuture) }
        try FileManager.default.removeItem(at: report)
        try FileManager.default.createSymbolicLink(at: report, withDestinationURL: file)
        #expect(throws: (any Error).self) { try AutomationTurn.completedAnswer(marker, report: report, since: .distantPast) }
    }

    @Test func sameRunbookAndTimeProduceTheSameRequest() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let template = "## Отчёт\n1. Проверить Jira\n2. Сохранить результат в report.md\n\n| Задача | Статус |"
        try template.write(to: file, atomically: true, encoding: .utf8)
        var automation = Automation(name: "Morning", trigger: .shortcut, projectID: UUID(), agentID: "lead", prompt: "")
        automation.files = [file.path]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(automation.hasInstructions)
        let first = try AutomationTurn.prepare(automation, now: now).question
        #expect(first.hasSuffix(template))
        #expect(!first.contains("without retyping or editing it"))
        #expect(first.contains("flag_for_user"))
        #expect(try AutomationTurn.prepare(automation, now: now).question == first)
        let updated = "Run this script\n```python\nprint(42)\n```"
        try updated.write(to: file, atomically: true, encoding: .utf8)
        let next = try AutomationTurn.prepare(automation, now: now).question
        #expect(next.hasSuffix(updated))
        #expect(next.contains("without retyping or editing it"))
        #expect(next.contains(String(decoding: try JSONEncoder().encode(automation.files), as: UTF8.self)))
        automation.files = []
        #expect(throws: Automation.InstructionError.missing) { try AutomationTurn.prepare(automation, now: now).question }
        automation.projectID = nil
        automation.prompt = "Write the full report."
        let chat = try AutomationTurn.prepare(automation, now: now).question
        #expect(chat.hasSuffix(automation.prompt))
        #expect(!chat.contains("flag_for_user") && !chat.contains("Only look") && !chat.contains("answer briefly"))
    }

    @Test func automationUsesTheExistingAutoGateAndReportsBlockedSteps() {
        let command = ToolCall(id: "1", name: "shell")
        let spec = ToolSpec(name: "shell", description: "Run", risk: .external, alwaysAsks: true)
        #expect(AutomationTurn.mode.verdict(for: command, spec: spec) == .allow)
        #expect(AgentMode.manual.verdict(for: command, spec: spec) == .ask)
        #expect(AutomationTurn.trouble([(tool: "shell", state: .denied, output: "blocked")]) != nil)
        #expect(AutomationTurn.trouble([(tool: "shell", state: .stopped, output: "")]) != nil)
    }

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
