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
