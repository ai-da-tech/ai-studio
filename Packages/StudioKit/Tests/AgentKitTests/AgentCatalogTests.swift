import AgentKit
import Testing

@Test func agentCatalogPreservesConfiguredProfilesAndOrder() {
    let custom = AgentProfile(id: "writer", displayName: "Dev", systemPrompt: "Write", model: "")
    let external = AgentProfile(id: "remote", displayName: "Dev", systemPrompt: "", model: "acp:remote")
    var duplicate = custom
    duplicate.systemPrompt = "Other"
    let all = [AgentProfile.dev, custom, duplicate, external]
    #expect(AgentProfile.catalog(all) == [.dev, custom, external])
    #expect(AgentProfile.catalog(all, selected: ["remote", "writer", "removed"]) == [custom, external])
    #expect(AgentProfile.catalog(all, selected: ["writer"]) == [custom])
    #expect(AgentProfile.catalog(all, selected: []).isEmpty)
    #expect(AgentProfile.catalog(all, selected: ["removed"]).isEmpty)
}
