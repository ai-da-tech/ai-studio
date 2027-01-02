import Foundation
import GRDB
import Secrets
@testable import Store
import Testing

private let postgres = MCPServerConfig(name: "db", transport: .stdio(command: "npx", args: [], env: [
    "POSTGRES_HOST": "localhost", "POSTGRES_USER": "me", "POSTGRES_PASSWORD": "s3cret",
]))
private let github = MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer ghp_x"]))

@Test func secretNamesAreRecognised() {
    for name in ["JIRA_API_TOKEN", "POSTGRES_PASSWORD", "REDIS_PWD", "MDB_MCP_CONNECTION_STRING", "Authorization", "AWS_SECRET_ACCESS_KEY", "client_secret"] {
        #expect(MCPSecrets.isSecret(name: name), "\(name)")
    }
    for name in ["POSTGRES_HOST", "JIRA_URL", "REDIS_PORT", "X-Gitlab-Enabled-Mcp-Server-Toolsets"] {
        #expect(!MCPSecrets.isSecret(name: name), "\(name)")
    }
}

@Test func urlsCarryingAPasswordAreSecretsWhateverTheirName() {
    for value in ["amqps://user:p%40ss@mq.example.com:5671", "http://guest:guest@localhost:15672", "redis://:pw@host:6379/0"] {
        #expect(MCPSecrets.isSecret(name: "RABBITMQ_AMQP_ENDPOINT", value: value), "\(value)")
    }
    for value in ["https://mq.example.com", "http://user@host:15672", "https://host/path@x", "localhost:9092", "a:b@c"] {
        #expect(!MCPSecrets.isSecret(name: "RABBITMQ_AMQP_ENDPOINT", value: value), "\(value)")
    }
}

@Test func secretsLeaveTheDatabaseAndComeBackForTheServer() throws {
    let vault = MemoryVault()
    let database = try StudioDatabase(vault: vault)
    var project = Project(name: "p", repositories: [], environment: .local)
    project.mcpServers = [postgres, github]
    let stored = try database.projects.add(project)
    guard case .stdio(_, _, let env) = stored.mcpServers[0].transport, case .http(_, let headers) = stored.mcpServers[1].transport else {
        Issue.record("transports changed kind"); return
    }
    #expect(env["POSTGRES_HOST"] == "localhost")
    #expect(env["POSTGRES_PASSWORD"].map(MCPSecrets.isReference) == true)
    #expect(headers["Authorization"].map(MCPSecrets.isReference) == true)
    #expect(vault.accounts.count == 2)
    #expect(try MCPSecrets.resolve(stored.mcpServers[0], from: vault) == postgres)
    #expect(try MCPSecrets.resolve(stored.mcpServers[1], from: vault) == github)
}

@Test func removedServersAndProjectsTakeTheirSecretsAlong() throws {
    let vault = MemoryVault()
    let database = try StudioDatabase(vault: vault)
    var project = Project(name: "p", repositories: [], environment: .local)
    project.mcpServers = [postgres, github]
    var stored = try database.projects.add(project)
    stored.mcpServers = [stored.mcpServers[1]]
    try database.projects.update(stored)
    #expect(vault.accounts.count == 1)
    #expect(vault.accounts.first?.contains(".github.header.Authorization") == true)
    try database.projects.remove(stored.id)
    #expect(vault.accounts.isEmpty)
}

@Test func anEditedSecretReplacesTheOldOne() throws {
    let vault = MemoryVault()
    let database = try StudioDatabase(vault: vault)
    var project = Project(name: "p", repositories: [], environment: .local)
    project.mcpServers = [github]
    var stored = try database.projects.add(project)
    stored.mcpServers = [MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer new"]))]
    try database.projects.update(stored)
    let saved = try #require(try database.projects.all().first?.mcpServers.first)
    #expect(try MCPSecrets.resolve(saved, from: vault).transport == .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer new"]))
    #expect(vault.accounts.count == 1)
}

@Test func secretsSavedBeforeTheVaultMoveOnce() throws {
    let vault = MemoryVault()
    let database = try StudioDatabase(vault: vault)
    let project = try database.projects.add(Project(name: "old", repositories: [], environment: .local))
    // A project saved before secrets went to the keychain: its password is in the database.
    try database.projects.updateWithoutVault(project, servers: [postgres])
    #expect(try database.projects.moveSecretsToVault() == 1)
    #expect(try database.projects.moveSecretsToVault() == 0)
    let server = try #require(try database.projects.all().first?.mcpServers.first)
    #expect(try MCPSecrets.resolve(server, from: vault) == postgres)
}

@Test func aMissingSecretSaysWhichOne() {
    let server = MCPServerConfig(name: "db", transport: .stdio(command: "x", args: [], env: ["POSTGRES_PASSWORD": "keychain:mcp.gone"]))
    #expect(throws: MCPSecrets.MissingSecret.self) { try MCPSecrets.resolve(server, from: MemoryVault()) }
}

/// GitHub's server added by itself refers to AI Studio's own GitHub token after its scheme; resolving fills it in,
/// and removing the server doesn't count that token as the server's to delete.
@Test func theGitHubServerUsesAIStudiosTokenWithoutOwningIt() throws {
    let vault = MemoryVault()
    try vault.save("ghp_mine", as: "github-token")
    let server = MCPCatalog.gitHubServer(tokenAccount: "github-token")
    #expect(MCPCatalog.isGitHubServer(server))
    let resolved = try MCPSecrets.resolve(server, from: vault)
    guard case .http(_, let headers) = resolved.transport else { Issue.record("not http"); return }
    #expect(headers["Authorization"] == "Bearer ghp_mine")
    // Storing it again leaves the reference as it is.
    let stored = try MCPSecrets.store(server, of: UUID(), in: vault)
    #expect(stored == server)
    #expect(MCPCatalog.remotesAreOnGitHub("origin\tgit@github.com:rtmo0/t.project.git (fetch)\n"))
    #expect(MCPCatalog.remotesAreOnGitHub("origin\thttps://github.com/a/b (push)\n"))
    #expect(!MCPCatalog.remotesAreOnGitHub("origin\tgit@gitlab.com:a/b.git (fetch)\n"))
}

@Test func sharedServersKeepVSCodesShapeAndTheirSecretsInTheKeychain() throws {
    let vault = MemoryVault()
    let file = FileManager.default.temporaryDirectory.appending(path: "mcp-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let saved = try SharedMCPServers.save([postgres, github], to: file, vault: vault)
    let text = try String(contentsOf: file, encoding: .utf8)
    #expect(text.contains("\"servers\"") && text.contains("\"type\" : \"http\"") && !text.contains("s3cret") && !text.contains("ghp_x"))
    let loaded = SharedMCPServers.load(from: file)
    #expect(loaded == saved)
    #expect(try MCPSecrets.resolve(loaded[0], from: vault) == postgres)
    #expect(try MCPSecrets.resolve(loaded[1], from: vault) == github)
}

@Test func projectsServersWinOverSharedOnesByName() {
    let mine = MCPServerConfig(name: "github", transport: .stdio(command: "gh-mcp", args: [], env: [:]))
    #expect(MCPServerConfig.merged([mine], shared: [github, postgres]).map(\.name) == ["github", "db"])
    #expect(MCPServerConfig.merged([mine], shared: [github, postgres])[0] == mine)
}

@Test func serversArePastedInAnyShapeVSCodeShows() {
    let whole = #"{"servers": {"gh": {"type": "http", "url": "https://api.githubcopilot.com/mcp/"}}}"#
    let settings = #"{"mcp": {"servers": {"gh": {"type": "http", "url": "https://x.example/mcp"}}}}"#
    let entries = #"{"fs": {"command": "fs-mcp", "args": ["~/Sources"]}, "old": {"type": "sse", "url": "https://y.example/sse"}}"#
    let bare = #""gh": {"url": "https://x.example/mcp", "headers": {"Authorization": "Bearer t"}},"#
    let one = #"{"type": "http", "url": "https://z.example/mcp"}"#
    #expect(MCPServerConfig.servers(inSnippet: whole).map(\.name) == ["gh"])
    #expect(MCPServerConfig.servers(inSnippet: settings).first?.transport == .http(url: "https://x.example/mcp", headers: [:]))
    #expect(MCPServerConfig.servers(inSnippet: entries).map(\.transport.kind) == [.stdio, .sse])
    #expect(MCPServerConfig.servers(inSnippet: bare).first?.transport == .http(url: "https://x.example/mcp", headers: ["Authorization": "Bearer t"]))
    #expect(MCPServerConfig.servers(inSnippet: one, name: "z").map(\.name) == ["z"])
    #expect(MCPServerConfig.servers(inSnippet: "not json").isEmpty)
}

@Test func failedProjectUpdateRestoresSecrets() throws {
    let vault = MemoryVault()
    let database = try StudioDatabase(vault: vault)
    var project = Project(name: "p", repositories: [], environment: .local)
    project.mcpServers = [postgres, github]
    let stored = try database.projects.add(project)
    try database.writer.write { db in
        try db.execute(sql: "CREATE TRIGGER reject_update BEFORE UPDATE ON project BEGIN SELECT RAISE(ABORT, 'test'); END")
    }
    project.mcpServers = [MCPServerConfig(name: "db", transport: .stdio(
        command: "npx", args: [], env: ["POSTGRES_PASSWORD": "changed", "NEW_PASSWORD": "new"]
    ))]
    #expect(throws: DatabaseError.self) { try database.projects.update(project) }
    #expect(vault.accounts.count == 2)
    #expect(try MCPSecrets.resolve(stored.mcpServers[0], from: vault) == postgres)
    #expect(try MCPSecrets.resolve(stored.mcpServers[1], from: vault) == github)
}
