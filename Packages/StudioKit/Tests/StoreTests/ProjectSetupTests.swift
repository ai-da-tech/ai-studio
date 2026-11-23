import Foundation
import GRDB
import Store
import Testing

@Test(arguments: [
    ("ai-da-tech/ai-studio", "https://github.com/ai-da-tech/ai-studio", "ai-studio"),
    ("github.com/ai-da-tech/ai-studio", "https://github.com/ai-da-tech/ai-studio", "ai-studio"),
    ("https://github.com/ai-da-tech/ai-studio.git", "https://github.com/ai-da-tech/ai-studio.git", "ai-studio"),
    ("git@github.com:ai-da-tech/ai-editor.git", "git@github.com:ai-da-tech/ai-editor.git", "ai-editor"),
])
func repositoryAddresses(text: String, url: String, name: String) throws {
    let address = try #require(RepositoryAddress(text))
    #expect(address.url == url)
    #expect(address.name == name)
}

@Test(arguments: ["", "ai-studio", "a/b/c", "owner/", "two words/repo"])
func notRepositoryAddresses(text: String) {
    #expect(RepositoryAddress(text) == nil)
}

@Test func sshHostsSkipPatternsAndRepeats() {
    let config = """
    Host build-mac
      HostName 10.0.0.5
    Host *.internal gpu-box
      User me
    host=gpu-box
    Host !bad ci?
    """
    #expect(ProjectSetupCatalog.sshHosts(config: config) == ["build-mac", "gpu-box"])
}

@Test func mcpServersFromVSCodeAndMcpJsonConfigs() {
    let vsCode = Data(#"""
    {"servers": {
      "github": {"type": "http", "url": "https://api.githubcopilot.com/mcp/", "headers": {"Authorization": "Bearer x"}},
      "files": {"type": "stdio", "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", 1], "env": {"DEBUG": "1"}},
      "old": {"type": "sse", "url": "https://example.com/sse"},
      "broken": {"type": "stdio"}
    }, "inputs": []}
    """#.utf8)
    #expect(MCPServerConfig.servers(inConfig: vsCode) == [
        MCPServerConfig(name: "files", transport: .stdio(command: "npx", args: ["-y", "@modelcontextprotocol/server-filesystem", "1"], env: ["DEBUG": "1"])),
        MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: ["Authorization": "Bearer x"])),
        MCPServerConfig(name: "old", transport: .sse(url: "https://example.com/sse", headers: [:])),
    ])
    let mcpJSON = Data(#"{"mcpServers": {"figma": {"command": "bunx", "args": ["figma-mcp"]}, "remote": {"url": "https://x.dev/mcp"}}}"#.utf8)
    #expect(MCPServerConfig.servers(inConfig: mcpJSON).map(\.transport.kind) == [.stdio, .http])
    #expect(MCPServerConfig.servers(inConfig: Data("not json".utf8)).isEmpty)
}

@Test func shellWordsSplitAndQuote() {
    #expect(ShellWords.split(#"npx -y "@scope/server name" --root '/tmp/a b' x\ y"#) == ["npx", "-y", "@scope/server name", "--root", "/tmp/a b", "x y"])
    #expect(ShellWords.split("  ") == [])
    #expect(ShellWords.split(#"a "" b"#) == ["a", "", "b"])
    let words = ["node", "server.js", "--name", "it's here", ""]
    #expect(ShellWords.split(ShellWords.join(words)) == words)
}

@Test func keyValueLines() {
    #expect(KeyValueLines.parse("A=1\n  B = two=2 \n\nnot a pair\n=x", separator: "=") == ["A": "1", "B": "two=2"])
    #expect(KeyValueLines.parse("Authorization: Bearer t\nX-Id:7", separator: ":") == ["Authorization": "Bearer t", "X-Id": "7"])
    #expect(KeyValueLines.format(["B": "2", "A": "1"], separator: "=") == "A=1\nB=2")
}

@Test func completeServersHaveACommandOrAURL() {
    #expect(MCPServerConfig(name: "a", transport: .stdio(command: "npx", args: [], env: [:])).isComplete)
    #expect(!MCPServerConfig(name: "a", transport: .stdio(command: " ", args: [], env: [:])).isComplete)
    #expect(MCPServerConfig(name: "a", transport: .http(url: "https://x.dev/mcp", headers: [:])).isComplete)
    #expect(!MCPServerConfig(name: "a", transport: .sse(url: "x.dev", headers: [:])).isComplete)
}

@Test func projectsKeepTheirSetup() throws {
    let projects = try StudioDatabase().projects
    let added = try projects.add(Project(
        name: "ai-studio",
        source: .repository(url: "https://github.com/ai-da-tech/ai-studio"),
        environment: .ssh(host: "build-mac", path: "~/src/ai-studio"),
        agentIDs: ["dev", "review"],
        mcpServers: [MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: [:]))]
    ))
    #expect(try projects.all() == [added])
    #expect(added.environment.kind == .ssh)
}

@Test func theSameSourceInAnotherEnvironmentIsAnotherProject() throws {
    let projects = try StudioDatabase().projects
    let source = ProjectSource.repository(url: "https://github.com/ai-da-tech/ai-studio")
    let local = try projects.add(Project(name: "ai-studio", source: source, environment: .local(path: "/tmp/ai-studio")))
    let sandbox = try projects.add(Project(name: "ai-studio", source: source, environment: .sandbox(kit: "")))
    let again = try projects.add(Project(name: "renamed", source: source, environment: .sandbox(kit: "")))
    #expect(local.id != sandbox.id)
    #expect(again.id == sandbox.id)
    #expect(try projects.all().count == 2)
}

@Test func aVersionOneDatabaseGainsSourcesFromItsFolders() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    // The database as the first release of projects left it.
    let old = try DatabaseQueue(path: url.path)
    try old.write { db in
        try db.execute(sql: """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations VALUES ('v1: projects');
            CREATE TABLE project (id BLOB PRIMARY KEY, name TEXT NOT NULL, environment TEXT NOT NULL, createdAt DATETIME NOT NULL);
            INSERT INTO project VALUES (randomblob(16), 'kept', '{"local":{"path":"/tmp/kept"}}', '2026-11-23 15:00:00.000');
            """)
    }
    try old.close()
    let project = try #require(try StudioDatabase(url: url).projects.all().first)
    #expect(project.source == .folder(path: "/tmp/kept"))
    #expect(project.environment == .local(path: "/tmp/kept"))
    #expect(project.agentIDs == ["default"])
    #expect(project.mcpServers.isEmpty)
}

@Test func editingKeepsTheSource() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/edited"))
    project.name = "Edited"
    project.source = .repository(url: "https://example.com/other")
    project.environment = .sandbox(kit: "claude")
    project.agentIDs = ["dev"]
    project.mcpServers = [MCPServerConfig(name: "files", transport: .stdio(command: "npx", args: ["server"], env: [:]))]
    try projects.update(project)
    let stored = try #require(try projects.all().first)
    #expect(stored.name == "Edited")
    #expect(stored.source == .folder(path: "/tmp/edited"))
    #expect(stored.environment == .sandbox(kit: "claude"))
    #expect(stored.agentIDs == ["dev"])
    #expect(stored.mcpServers == project.mcpServers)
}

@Test func aVersionTwoDatabaseKeepsChosenServersAsIncomplete() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let old = try DatabaseQueue(path: url.path)
    try old.write { db in
        try db.execute(sql: """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations VALUES ('v1: projects'), ('v2: project source, agents and MCP servers');
            CREATE TABLE project (id BLOB PRIMARY KEY, name TEXT NOT NULL, environment TEXT NOT NULL, createdAt DATETIME NOT NULL,
                source TEXT NOT NULL DEFAULT '{}', agentIDs TEXT NOT NULL DEFAULT '["default"]', mcpServers TEXT NOT NULL DEFAULT '[]');
            INSERT INTO project VALUES (randomblob(16), 'a', '{"local":{"path":"/tmp/a"}}', '2026-11-23 15:00:00.000',
                '{"folder":{"path":"/tmp/a"}}', '["default"]', '["TalkToFigma"]');
            INSERT INTO project VALUES (randomblob(16), 'b', '{"local":{"path":"/tmp/b"}}', '2026-11-23 15:00:00.000',
                '{"folder":{"path":"/tmp/b"}}', '["default"]', '[]');
            """)
    }
    try old.close()
    let projects = try StudioDatabase(url: url).projects.all()
    #expect(projects.map(\.mcpServers) == [
        [MCPServerConfig(name: "TalkToFigma", transport: .stdio(command: "", args: [], env: [:]))],
        [],
    ])
}

@Test func aVersionThreeSandboxKeepsItsImageAsTheKit() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let old = try DatabaseQueue(path: url.path)
    try old.write { db in
        try db.execute(sql: """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations VALUES ('v1: projects'), ('v2: project source, agents and MCP servers'), ('v3: MCP server configs');
            CREATE TABLE project (id BLOB PRIMARY KEY, name TEXT NOT NULL, environment TEXT NOT NULL, createdAt DATETIME NOT NULL,
                source TEXT NOT NULL DEFAULT '{}', agentIDs TEXT NOT NULL DEFAULT '["default"]', mcpServers TEXT NOT NULL DEFAULT '[]');
            INSERT INTO project VALUES (randomblob(16), 't.project', '{"sandbox":{"image":""}}', '2026-11-23 15:00:00.000',
                '{"folder":{"path":"/tmp/t"}}', '["default"]', '[]');
            """)
    }
    try old.close()
    #expect(try StudioDatabase(url: url).projects.all().first?.environment == .sandbox(kit: ""))
}
