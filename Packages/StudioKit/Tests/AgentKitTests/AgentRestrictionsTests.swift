import AgentKit
import Foundation
import Testing

@Test func forgeRestrictionsRequireConsentAndPreserveExternalDenials() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for name in ["gitlab_merge_merge_request", "github_merge_pull_request", "github_enable_auto_merge"] {
        let spec = ToolSpec(name: "mcp__team__" + name, description: "", risk: .external)
        #expect(AgentAction.restriction(for: spec, handle: "dev", project: nil, defaults: defaults) == .ask)
        defaults.set("deny", forKey: AgentAction.external.key("dev"))
        #expect(AgentAction.restriction(for: spec, handle: "dev", project: nil, defaults: defaults) == .deny)
        defaults.removeObject(forKey: AgentAction.external.key("dev"))
    }
}

@Test func engineStartupRequiresOneTimeConsentEvenWhenNoRuleWasConfigured() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let spec = ToolSpec(name: "docker_engine_start", description: "", risk: .write, alwaysAsks: true)
    #expect(AgentAction.restriction(for: spec, handle: "dev", project: nil, defaults: defaults) == .ask)
    defaults.set("deny", forKey: AgentAction.infrastructure.key("dev"))
    #expect(AgentAction.restriction(for: spec, handle: "dev", project: nil, defaults: defaults) == .deny)
}

@Test func restrictionsAreScopedAndCannotLoosenSharedRules() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let project = UUID()
    let spec = ToolSpec(name: "mcp__team__gitlab_approve_merge_request", description: "", risk: .external)
    func rule(_ handle: String, _ id: UUID?) -> AgentAction.Rule {
        AgentAction.restriction(for: spec, handle: handle, project: id, defaults: defaults)
    }
    #expect(rule("dev", project) == .inherit)
    defaults.set("ask", forKey: AgentAction.review.key("dev", project: project))
    #expect(rule("dev", project) == .ask)
    #expect(rule("review", project) == .inherit)
    #expect(rule("dev", nil) == .inherit)
    defaults.set("deny", forKey: AgentAction.review.key("dev"))
    #expect(rule("dev", project) == .deny)
    #expect(AgentAction.category(.init(name: "create_task", description: "", risk: .write)) == .delegation)
    #expect(AgentAction.category(.init(name: "shell", description: "", risk: .external)) == .commands)
    #expect(AgentAction.category(.init(name: "jira_get_issue", description: "", risk: .read)) == nil)
}

@Test func environmentRulesOnlyTightenTheSelectedScope() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let project = UUID()
    func decision(_ environment: String) -> AgentAction.Rule {
        AgentAction.restriction(for: .init(name: "shell", description: "", risk: .write), handle: "dev",
                                project: project, environment: environment, defaults: defaults)
    }
    defaults.set("deny", forKey: AgentAction.commands.key("dev", environment: "ssh"))
    defaults.set("ask", forKey: AgentAction.commands.key("dev", project: project, environment: "ssh"))
    #expect(decision("ssh") == .deny)
    #expect(decision("local") == .inherit)
    defaults.set("ask", forKey: AgentAction.commands.key("dev", project: project))
    #expect(decision("sandbox") == .ask)
}
