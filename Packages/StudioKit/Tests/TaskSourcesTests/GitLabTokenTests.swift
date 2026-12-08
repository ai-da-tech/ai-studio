import Foundation
import Secrets
import Store
import Testing
@testable import TaskSources

/// A GitLab source without a token of its own reads with the project's GitLab MCP server's, on the same host.
@Suite struct GitLabTokenTests {
    @Test func aSourceUsesTheMCPServersToken() throws {
        let vault = MemoryVault()
        let server = MCPServerConfig(name: "gitlab", transport: .stdio(command: "AIStudio", args: ["mcp", "gitlab"],
                                                                       env: ["GITLAB_HOST": "gitlab.acme.com", "GITLAB_TOKEN": "glpat-1"]))
        let stored = try MCPSecrets.store(server, of: UUID(), in: vault)
        #expect(TaskSourceSync.mcpGitLabToken(host: "gitlab.acme.com", in: [stored], vault: vault) == "glpat-1")
        #expect(TaskSourceSync.mcpGitLabToken(host: "gitlab.com", in: [stored], vault: vault) == nil)
        #expect(TaskSourceSync.host(of: "https://GitLab.acme.com/") == "gitlab.acme.com")
    }

    @Test func aServerWithoutAHostIsGitLabDotCom() {
        let server = MCPServerConfig(name: "gitlab", transport: .stdio(command: "x", args: [], env: ["GITLAB_TOKEN": "glpat-2"]))
        #expect(TaskSourceSync.mcpGitLabToken(host: "gitlab.com", in: [server], vault: MemoryVault()) == "glpat-2")
    }
}

/// A project with an Atlassian MCP server is offered a Jira source with that account, which reads with its token.
@Suite struct JiraFromMCPTests {
    @Test func theServerSuggestsASourceAndLendsItsToken() throws {
        let vault = MemoryVault()
        let server = MCPServerConfig(name: "atlassian", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: [
            "JIRA_URL": "https://acme.atlassian.net", "JIRA_USERNAME": "me@acme.com", "JIRA_API_TOKEN": "tok",
        ]))
        let stored = try MCPSecrets.store(server, of: UUID(), in: vault)
        let kind = try #require(TaskSourceSync.suggestedJira(from: [stored], besides: []))
        guard case .jira(let site, let email, let jql) = kind else { Issue.record("not Jira"); return }
        #expect(site == "https://acme.atlassian.net" && email == "me@acme.com" && jql.contains("currentUser()"))
        #expect(TaskSourceSync.mcpJiraToken(site: site, email: "ME@acme.com", in: [stored], vault: vault) == "tok")
        #expect(TaskSourceSync.suggestedJira(from: [stored], besides: [TaskSourceConfig(kind: kind)]) == nil)
    }

    @Test func theServerLendsItsTokenToWritesToo() throws {
        let vault = MemoryVault()
        let server = MCPServerConfig(name: "atlassian", transport: .stdio(command: "atlassian-mcp", args: ["stdio"], env: [
            "JIRA_URL": "https://acme.atlassian.net", "JIRA_USERNAME": "me@acme.com", "JIRA_API_TOKEN": "tok",
        ]))
        let stored = try MCPSecrets.store(server, of: UUID(), in: vault)
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: ""))
        #expect(throws: TaskSourceError.self) { try TaskSourceReport.writer(for: source, vault: vault, atlassianMCP: nil) }
        #expect(try TaskSourceReport.writer(for: source, vault: vault, atlassianMCP: nil, mcpServers: [stored]) != nil)
    }
}

/// A tracker's states are read as statuses: by the source's own settings, by their names' words, by their phase.
@Suite struct TrackerStateTests {
    private func item(_ state: String?, _ phase: TrackerPhase?, open: Bool = true) -> SourceItem {
        SourceItem(reference: "SHN-1", title: "t", details: "", url: "", isOpen: open, state: state, phase: phase)
    }

    @Test func statesMapToStatuses() {
        #expect(TaskSourceReport.status(of: item("В разработке", .inProgress)) == .running)
        #expect(TaskSourceReport.status(of: item("Создана", .toDo)) == .queued)
        #expect(TaskSourceReport.status(of: item("Code Review", .inProgress)) == .review)
        #expect(TaskSourceReport.status(of: item("Тестирование", .inProgress)) == .review)
        #expect(TaskSourceReport.status(of: item("Согласование", .inProgress)) == .running)
        #expect(TaskSourceReport.status(of: item("Готово", .done, open: false)) == nil)
        let named = TrackerSyncSettings(isOn: true, states: [.review: "Согласование"])
        #expect(TaskSourceReport.status(of: item("Согласование", .inProgress), settings: named) == .review)
    }
}
