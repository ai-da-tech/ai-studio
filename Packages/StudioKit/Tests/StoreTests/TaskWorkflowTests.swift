import Store
import Foundation
import Testing

@Test func workflowRequiresAnAnswerFromTheCurrentAgentAndExplicitAcceptance() throws {
    let task = UUID()
    let now = Date()
    let first = TaskWorkflow.Stage(agent: "dev", instructions: "Implement")
    let next = TaskWorkflow.Stage(agent: "review", instructions: "Check")
    var flow = TaskWorkflow(stages: [first, next])
    func entry(_ handle: String, at date: Date, prompt: String = "Implement", error: String? = nil) -> TaskEntry {
        TaskEntry(taskID: task, kind: .turn(agentID: handle, prompt: prompt, answer: "Answer", steps: [], error: error), at: date)
    }
    let outOfOrder = flow.start(next.id, available: ["review"])
    #expect(!outOfOrder)
    let missingAgent = flow.start(first.id, available: ["review"])
    #expect(!missingAgent)
    let started = flow.start(first.id, available: ["dev"], now: now)
    #expect(started)
    flow.accept(first.id, entries: [entry("dev", at: now.addingTimeInterval(-1)), entry("review", at: now)])
    #expect(flow.current?.id == first.id)
    flow.accept(first.id, entries: [entry("dev", at: now, error: "failed")])
    #expect(flow.current?.id == first.id)
    flow.accept(first.id, entries: [entry("dev", at: now, prompt: "Unrelated")])
    #expect(flow.current?.id == first.id)
    flow.accept(first.id, entries: [entry("dev", at: now, prompt: "Back\n\nImplement")])
    #expect(flow.current?.id == next.id)
    #expect(flow.template.current?.agent == "dev")
    #expect(flow.template.stages.allSatisfy { !$0.accepted && $0.started == nil })
    #expect(try JSONDecoder().decode(TaskWorkflow.self, from: JSONEncoder().encode(flow)) == flow)
}

@Test func reviewLinksRequireTheMatchingServer() throws {
    let lab = try #require(TaskReviewLink(URL(string: "https://git.example/team/sub/app/-/merge_requests/43")!))
    #expect(lab.gitLab && lab.number == 43 && lab.repository == "team/sub/app")
    let hub = try #require(TaskReviewLink(URL(string: "https://github.com/team/app/pull/42")!))
    #expect(!hub.gitLab && hub.matches(MCPCatalog.gitHubActionsServer()))
    #expect(!lab.matches(MCPCatalog.gitHubActionsServer()))
    #expect(TaskReviewLink(URL(string: "https://github.com/team/app/issues/1")!) == nil)
    #expect(TaskReviewLink(URL(string: "https://github.com/team/app/pull/0")!) == nil)
    let preset = try #require(MCPCatalog.presets.first { $0.id == "gitlab" })
    #expect(lab.matches(preset.server(named: "gitlab", values: ["GITLAB_HOST": "git.example"])))
    #expect(!lab.matches(preset.server(named: "gitlab", values: ["GITLAB_HOST": "other.example"])))
}
