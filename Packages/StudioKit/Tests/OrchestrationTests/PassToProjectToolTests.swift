import AgentKit
import Foundation
import Orchestration
import Store
import Testing

private actor Passed {
    var calls: [String] = []
    func add(_ call: String) { calls.append(call) }
}

@Test func aTaskIsPassedOnToAnAgentOfAnotherProject() async throws {
    let passed = Passed()
    let tool = PassToProjectTool(targets: [.init(name: "deploy", agents: ["ops", "default"])]) { project, agent, note in
        await passed.add("\(project) @\(agent): \(note)")
        return "ok"
    }
    #expect(tool.spec.risk == .write && tool.spec.alwaysAsks)
    #expect(tool.spec.description.contains("deploy (@ops, @default)"))

    let done = try await tool.call(.object(["project": .string("Deploy"), "agent": .string("@OPS"), "note": .string("Roll out v1.4 to stage")]))
    #expect(!done.isError && done.content == "ok")
    #expect(await passed.calls == ["deploy @ops: Roll out v1.4 to stage"])

    let noProject = try await tool.call(.object(["project": .string("web"), "agent": .string("ops"), "note": .string("x")]))
    #expect(noProject.isError && noProject.content.contains("deploy"))
    let noAgent = try await tool.call(.object(["project": .string("deploy"), "agent": .string("dev"), "note": .string("x")]))
    #expect(noAgent.isError && noAgent.content.contains("@ops"))
    let noNote = try await tool.call(.object(["project": .string("deploy"), "agent": .string("ops"), "note": .string(" ")]))
    #expect(noNote.isError)
    #expect(await passed.calls.count == 1)
}

@Test func theHandoverCarriesWhatWasDone() {
    let task = ProjectTask(projectID: UUID(), title: "Cache the price list", details: "Prices load slowly on the home page.")
    let entries = [
        TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Do it", answer: "An early draft.", steps: [], error: nil)),
        TaskEntry(taskID: task.id, kind: .published(branch: "feature/SHN-1-cache", commit: "a1b2c3d4e5", pullRequest: URL(string: "https://git.example.com/pr/7"))),
        TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Finish", answer: "Done: the list is cached for 5 minutes.", steps: [], error: nil)),
        TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Again", answer: "", steps: [], error: "Timed out")),
    ]
    let text = task.handover(projectName: "shop", entries: entries, note: "Deploy the branch to stage with site.yml.")
    #expect(text.hasPrefix("Passed on from the project shop, task “Cache the price list”."))
    #expect(text.contains("Prices load slowly"))
    #expect(text.contains("Commit a1b2c3d4e5 on the branch feature/SHN-1-cache, pull request https://git.example.com/pr/7"))
    #expect(text.contains("@dev's last word there:\nDone: the list is cached for 5 minutes."))
    #expect(text.hasSuffix("What to do here:\nDeploy the branch to stage with site.yml."))

    let briefing = task.briefing(projectName: "shop", entries: [TaskEntry(taskID: task.id, kind: .passedOn(project: UUID(), projectName: "deploy", task: UUID(), agent: "ops", note: "Roll it out", by: nil))])
    #expect(briefing.contains("The user passed the task on to @ops in the project deploy: Roll it out"))
}
