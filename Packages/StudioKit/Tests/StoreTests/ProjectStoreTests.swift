import Foundation
import Store
import Testing

@Test func addedFolderBecomesALocalProjectNamedAfterIt() throws {
    let projects = try StudioDatabase().projects
    let project = try projects.addLocal(folder: URL(filePath: "/Users/me/Sources/ai-studio/"))
    #expect(project.name == "ai-studio")
    #expect(project.repositories.map(\.source) == [.folder(path: "/Users/me/Sources/ai-studio")])
    #expect(project.repositories.map(\.path) == ["/Users/me/Sources/ai-studio"])
    #expect(project.environment == .local)
    #expect(project.localFolders.map(\.path) == ["/Users/me/Sources/ai-studio"])
    #expect(try projects.all() == [project])
}

@Test func addingTheSameFolderTwiceKeepsOneProject() throws {
    let projects = try StudioDatabase().projects
    let first = try projects.addLocal(folder: URL(filePath: "/tmp/one"))
    let again = try projects.addLocal(folder: URL(filePath: "/tmp/../tmp/one/"))
    #expect(again.id == first.id)
    #expect(try projects.all().count == 1)
}

@Test func addingAFolderAProjectHasAlreadyGivesThatProject() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/front"))
    project.repositories.append(ProjectRepository(name: "back", source: .folder(path: "/tmp/back"), path: "/tmp/back"))
    try projects.update(project)
    #expect(try projects.addLocal(folder: URL(filePath: "/tmp/back/")).id == project.id)
    #expect(try projects.addLocal(folder: URL(filePath: "/tmp/front")).id == project.id)
    #expect(try projects.addLocal(folder: URL(filePath: "/tmp/other")).id != project.id)
}

@Test func teamsOfPeopleAreKeptWithTheProject() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/teams"))
    #expect(project.peopleTeams.isEmpty)
    project.peopleTeams = [PeopleTeam(name: "Analysts", members: [TeamMember(id: "a1", name: "Ann")], groups: ["analysts"],
                                      teamField: TeamFieldMatch(value: "42"), projects: ["RD"], stuckDays: 3, workLimit: 2)]
    try projects.update(project)
    #expect(try projects.all().first?.peopleTeams == project.peopleTeams)
}

@Test func projectsAreListedByNameIgnoringCase() throws {
    let projects = try StudioDatabase().projects
    for name in ["beta", "Alpha", "gamma"] {
        try projects.addLocal(folder: URL(filePath: "/tmp/\(name)"))
    }
    #expect(try projects.all().map(\.name) == ["Alpha", "beta", "gamma"])
}

@Test func renameAndRemove() throws {
    let projects = try StudioDatabase().projects
    let project = try projects.addLocal(folder: URL(filePath: "/tmp/site"))
    try projects.rename(project.id, to: "  ai-da.tech ")
    #expect(try projects.all().first?.name == "ai-da.tech")
    try projects.rename(project.id, to: "   ")
    #expect(try projects.all().first?.name == "ai-da.tech")
    try projects.remove(project.id)
    #expect(try projects.all().isEmpty)
}

@Test func projectsSurviveReopeningTheDatabase() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let added = try StudioDatabase(url: url).projects.addLocal(folder: URL(filePath: "/tmp/kept"))
    let reopened = try #require(try StudioDatabase(url: url).projects.all().first)
    #expect(reopened.id == added.id)
    #expect(reopened.name == added.name)
    #expect(reopened.environment == added.environment)
    #expect(abs(reopened.createdAt.timeIntervalSince(added.createdAt)) < 0.01)
}

@Test func changesDeliverTheCurrentListThenEveryUpdate() async throws {
    let projects = try StudioDatabase().projects
    var updates = projects.changes().makeAsyncIterator()
    #expect(try await updates.next()?.isEmpty == true)
    try projects.addLocal(folder: URL(filePath: "/tmp/watched"))
    #expect(try await updates.next()?.map(\.name) == ["watched"])
}

@Suite struct NestedRepositoriesTests {
    @Test func aFolderOfRepositoriesAddsEachAndARepositoryItself() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workspace-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["backend/shine/.git", "frontend/web/.git", "frontend/web/inner/.git", "pkg/go/cache/.git", "node_modules/x/.git", "docs"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let names = ProjectStore.repositories(in: root).map(\.name)
        #expect(names == ["shine", "web", "cache"])
        #expect(ProjectStore.repositories(in: root.appending(path: "frontend/web")).map(\.name) == ["web"])
        #expect(ProjectStore.repositories(in: root.appending(path: "docs")).map(\.name) == ["docs"])
    }
}

@Test func aProjectKeepsWhatItsAgentsRunOn() throws {
    let database = try StudioDatabase()
    var project = try database.projects.add(Project(name: "p", repositories: [], environment: .local))
    #expect(project.engines.isEmpty)
    project.engines["dev"] = AgentEngine(provider: "claudeSubscription", model: "claude-opus-5-5", effort: "high")
    try database.projects.update(project)
    #expect(try database.projects.all().first?.engines["dev"] == AgentEngine(provider: "claudeSubscription", model: "claude-opus-5-5", effort: "high"))
}

@Test func aTeamMemberKeepsItsMode() throws {
    let database = try StudioDatabase()
    var project = try database.projects.add(Project(name: "p", repositories: [], environment: .local))
    var member = ProjectAgent(handle: "planner", role: "Plans.")
    member.mode = "plan"
    project.team = [member]
    try database.projects.update(project)
    #expect(try database.projects.all().first?.team.first?.mode == "plan")
    // A team saved before modes reads without one.
    let old = try JSONDecoder().decode(ProjectAgent.self, from: Data(#"{"id":"\#(UUID().uuidString)","handle":"a","role":"","provider":"","model":"","tools":"all","whenToCall":"","tier":"standard","isCoordinator":false,"maxSteps":30,"dailyLimit":20}"#.utf8))
    #expect(old.mode == nil)
}

@Test func anEngineComesFromItsNearestLevel() {
    let common = AgentEngine(provider: "openAI", model: "", effort: "medium")
    // Nothing set: Settings'.
    var resolved = AgentEngine.resolve([(.chat, nil), (.project, nil), (.agent, nil)], common: common)
    #expect(resolved.provider == "openAI" && resolved.source == .common && resolved.effort == "medium" && resolved.effortSource == .common)
    // The project's provider wins over the agent's; the chat's effort over both.
    resolved = AgentEngine.resolve([
        (.chat, AgentEngine(effort: "max")),
        (.project, AgentEngine(provider: "claudeSubscription", model: "claude-opus-5-5")),
        (.agent, AgentEngine(provider: "anthropic", model: "claude-haiku-5-5", effort: "low")),
    ], common: common)
    #expect(resolved.provider == "claudeSubscription" && resolved.model == "claude-opus-5-5" && resolved.source == .project)
    #expect(resolved.effort == "max" && resolved.effortSource == .chat)
    // A model alone is taken on the provider below.
    resolved = AgentEngine.resolve([(.project, AgentEngine(model: "gpt-6")), (.agent, AgentEngine(provider: "openRouter"))], common: common)
    #expect(resolved.provider == "openRouter" && resolved.model == "gpt-6" && resolved.source == .project)
    resolved = AgentEngine.resolve([(.project, AgentEngine(model: "gpt-6"))], common: common)
    #expect(resolved.provider == "openAI" && resolved.model == "gpt-6" && resolved.source == .project)
}

@Test func aTaskCancelledInItsTrackerGoesAway() throws {
    let database = try StudioDatabase()
    let project = try database.projects.add(Project(name: "p", repositories: [], environment: .local))
    let source = TaskSourceConfig(kind: .linear(team: "ENG"))
    let open = SourceItem(reference: "A-1", title: "t", details: "", url: "", isOpen: true)
    _ = try database.tasks.sync([open, SourceItem(reference: "A-2", title: "u", details: "", url: "", isOpen: true)], from: source, in: project.id)
    #expect(try database.tasks.tasks(in: project.id).count == 2)
    let result = try database.tasks.sync([
        SourceItem(reference: "A-1", title: "t", details: "", url: "", isOpen: false, state: "Отменена"),
        SourceItem(reference: "A-2", title: "u", details: "", url: "", isOpen: false, state: "Done"),
    ], from: source, in: project.id)
    #expect(result.cancelled == 1 && result.closed == 0)
    #expect(try database.tasks.tasks(in: project.id).map(\.title) == ["u"])
}

@Test func presetsPutStrongModelsWhereThinkingPays() {
    let claude = ["low", "medium", "high", "xhigh", "max"]
    #expect(AgentPreset.economy.engine(for: "review", provider: "claudeSubscription", model: "default", efforts: claude)
            == AgentEngine(provider: "claudeSubscription", model: "haiku", effort: "low"))
    #expect(AgentPreset.balanced.engine(for: "dev", provider: "anthropic", model: "x", efforts: claude)
            == AgentEngine(provider: "anthropic", model: "claude-opus-5-5", effort: "medium"))
    // An unknown line keeps its model; the effort goes to the nearest the provider takes.
    #expect(AgentPreset.quality.engine(for: "dev", provider: "deepSeek", model: "deepseek-chat", efforts: ["none", "low", "high", "max"])
            == AgentEngine(provider: "deepSeek", model: "deepseek-chat", effort: "high"))
    #expect(AgentPreset.economy.engine(for: "review", provider: "llamaCpp", model: "m", efforts: []).effort.isEmpty)
    #expect(AgentPreset.economy.engine(for: "dev", provider: "deepSeek", model: "g", efforts: ["low", "high"]).effort == "low")
}

@Test func aServerServesEveryAgentUnlessSomeAreChosen() throws {
    var server = MCPServerConfig(name: "figma", transport: .stdio(command: "figma-mcp", args: [], env: [:]))
    #expect(server.serves("dev") && server.serves("designer"))
    server.agents = ["designer"]
    #expect(server.serves("designer") && !server.serves("dev"))
    // Saved before agents were chosen: every agent.
    let old = try JSONDecoder().decode(MCPServerConfig.self, from: Data(#"{"name":"gitlab","transport":{"http":{"url":"https://gitlab.test/mcp","headers":{}}}}"#.utf8))
    #expect(old.agents == nil && old.serves("dev"))
}

@Test func legacyLocalAgentEngineStaysLocal() {
    let old = AgentEngine(provider: "localEngine", model: "owner/weights")
    let common = AgentEngine(provider: "openAI", model: "remote")
    for level in [EngineSource.project, .chat, .agent] {
        let choice = AgentEngine.resolve([(level, old)], common: common)
        #expect(choice.provider == "llamaCpp")
        #expect(choice.model.isEmpty)
    }
}

@Test func removedProvidersFallBackToTheLevelBelow() {
    let common = AgentEngine(provider: "openAI", model: "gpt-5")
    for id in ["ollama", "lmStudio", "gemini", "grok", "onDevice"] {
        let choice = AgentEngine.resolve([(.chat, AgentEngine(provider: id, model: "x", effort: "low"))], common: common)
        #expect(choice.provider == "openAI" && choice.model == "gpt-5" && choice.effort == "low")
    }
}
