import AgentKit
import Foundation
import Store
import Testing
@testable import Orchestration

@Suite struct MemoryTests {
    @Test func notesAreKeptForEverywhereOrAProjectAndForgotten() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.add(Project(name: "Lime", repositories: [
            ProjectRepository(name: "lime", source: .folder(path: "/tmp/lime"), path: "/tmp/lime")
        ], environment: .local))
        let inProject = AgentMemory(store: database.memory, projectID: project.id, agentID: "dev")
        let inChat = AgentMemory(store: database.memory, projectID: nil, agentID: "default")
        #expect(inProject.prompt() == nil)

        let kept = try await inChat.tools[0].call(.object(["text": .string("The user writes in Russian.")]))
        #expect(kept.content.hasPrefix("Kept as "))
        _ = try await inProject.tools[0].call(.object(["text": .string("Deploys go through GitLab CI."), "scope": .string("project")]))
        #expect(try await inChat.tools[0].call(JSONValue.object(["text": .string("x"), "scope": .string("project")])).isError)

        let prompt = try #require(inProject.prompt())
        #expect(prompt.contains("The user writes in Russian.") && prompt.contains("(this project) Deploys go through GitLab CI."))
        #expect(inChat.prompt()?.contains("GitLab") == false)

        let id = String(kept.content.dropFirst("Kept as ".count).dropLast())
        #expect(try await inProject.tools[1].call(JSONValue.object(["id": .string(id)])).content == "Forgot \(id).")
        #expect(try database.memory.all().map(\.text) == ["Deploys go through GitLab CI."])
        #expect(try await inProject.tools[1].call(JSONValue.object(["id": .string(id)])).isError)
        #expect(inProject.tools.allSatisfy { $0.spec.risk == .write })
    }
}
