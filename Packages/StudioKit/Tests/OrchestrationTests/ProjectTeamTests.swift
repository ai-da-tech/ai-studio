import AgentKit
import Foundation
import Orchestration
import Store
import Testing

@Test func theLadderPutsItsLeadFirstAndTellsItWhomToCall() throws {
    let team = TeamTemplate.ladder.agents
    #expect(team.filter(\.isCoordinator).count == 1)
    let profiles = ProjectTeam.profiles(team)
    // One lead: the team's lead is `@lead`, as the built-in one, and runs big tasks with the task tools.
    #expect(profiles.first?.id == "lead")
    #expect(profiles.first?.systemPrompt.contains("create_task for each part, hand_off_task") == true)
    #expect(profiles.map(\.id).contains("paid-specialist"))
    let prompt = try #require(profiles.first?.systemPrompt)
    #expect(prompt.contains("- @planner: At the start of a complex task"))
    #expect(prompt.contains("- @paid-specialist (PAID — the last resort)"))
    #expect(prompt.contains("after at least two real attempts"))
    #expect(prompt.contains("- @scout (free): Quick lookups"))
    let scout = try #require(profiles.first { $0.id == "scout" })
    #expect(scout.systemPrompt.contains("You may only read"))
}

@Test func aSingleCoordinatorIsJustItsRole() {
    let profiles = ProjectTeam.profiles(TeamTemplate.single.agents)
    #expect(profiles.count == 1)
    #expect(!profiles[0].systemPrompt.contains("The team:"))
    #expect(ProjectTeam.profiles([ProjectAgent(handle: "quiet", role: "", tools: .none)])[0].toolNames == [])
    #expect(ProjectAgent.handle(from: "@Paid Specialist!") == "paidspecialist")
}

@Test func aProjectKeepsItsTeam() throws {
    let database = try StudioDatabase()
    var project = try database.projects.addLocal(folder: URL(filePath: "/tmp/team-\(UUID().uuidString)"))
    project.team = TeamTemplate.trio.agents
    try database.projects.update(project)
    #expect(try database.projects.all().first { $0.id == project.id }?.team == project.team)
}

@Test func anAgentKeepsItsEffortAndATeamSavedBeforeReadsWithout() throws {
    var agent = ProjectAgent(handle: "planner", role: "Plans.")
    agent.effort = "high"
    let again = try JSONDecoder().decode(ProjectAgent.self, from: JSONEncoder().encode(agent))
    #expect(again.effort == "high")
    // A team saved before efforts were kept has none: the provider's setting.
    var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as! [String: Any]
    old["effort"] = nil
    let before = try JSONDecoder().decode(ProjectAgent.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(before.effort == nil && before.handle == "planner")
}
