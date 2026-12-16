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
        repositories: [
            ProjectRepository(name: "ai-studio", source: .repository(url: "https://github.com/ai-da-tech/ai-studio"), path: "~/src/ai-studio"),
            ProjectRepository(name: "ai-editor", source: .repository(url: "https://github.com/ai-da-tech/ai-editor"), path: "~/src/ai-editor"),
        ],
        environment: .ssh(host: "build-mac"),
        agentIDs: ["dev", "review"],
        mcpServers: [MCPServerConfig(name: "github", transport: .http(url: "https://api.githubcopilot.com/mcp/", headers: [:]))]
    ))
    #expect(try projects.all() == [added])
    #expect(added.environment.kind == .ssh)
}

@Test func theSameSourceInAnotherEnvironmentIsAnotherProject() throws {
    let projects = try StudioDatabase().projects
    let repositories = [ProjectRepository(name: "ai-studio", source: .repository(url: "https://github.com/ai-da-tech/ai-studio"), path: "/tmp/ai-studio")]
    let local = try projects.add(Project(name: "ai-studio", repositories: repositories, environment: .local))
    let sandbox = try projects.add(Project(name: "ai-studio", repositories: repositories, environment: .sandbox(kit: "")))
    let again = try projects.add(Project(name: "renamed", repositories: repositories.map { var copy = $0; copy.id = UUID(); return copy }, environment: .sandbox(kit: "")))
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
    #expect(project.repositories.map(\.source) == [.folder(path: "/tmp/kept")])
    #expect(project.repositories.map(\.path) == ["/tmp/kept"])
    #expect(project.repositories.first?.name == "kept")
    #expect(project.environment == .local)
    #expect(project.agentIDs == ["default"])
    #expect(project.mcpServers.isEmpty)
}

@Test func editingKeepsTheSource() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/edited"))
    project.name = "Edited"
    project.repositories.append(ProjectRepository(name: "other", source: .repository(url: "https://example.com/other"), path: ""))
    project.environment = .sandbox(kit: "claude")
    project.agentIDs = ["dev"]
    project.mcpServers = [MCPServerConfig(name: "files", transport: .stdio(command: "npx", args: ["server"], env: [:]))]
    try projects.update(project)
    let stored = try #require(try projects.all().first)
    #expect(stored.name == "Edited")
    #expect(stored.repositories.map(\.name) == ["edited", "other"])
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

@Test func aVersionFiveProjectBecomesOneRepository() throws {
    let url = URL.temporaryDirectory.appending(path: "studio-\(UUID().uuidString)").appending(path: "studio.sqlite")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let old = try DatabaseQueue(path: url.path)
    try old.write { db in
        try db.execute(sql: """
            CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
            INSERT INTO grdb_migrations VALUES ('v1: projects'), ('v2: project source, agents and MCP servers'),
                ('v3: MCP server configs'), ('v4: sandboxes are Docker Sandboxes kits'), ('v5: tasks');
            CREATE TABLE project (id BLOB PRIMARY KEY, name TEXT NOT NULL, environment TEXT NOT NULL, createdAt DATETIME NOT NULL,
                source TEXT NOT NULL DEFAULT '{}', agentIDs TEXT NOT NULL DEFAULT '["default"]', mcpServers TEXT NOT NULL DEFAULT '[]');
            CREATE TABLE task (id BLOB PRIMARY KEY, projectID BLOB NOT NULL REFERENCES project(id) ON DELETE CASCADE, title TEXT NOT NULL,
                details TEXT NOT NULL DEFAULT '', status TEXT NOT NULL, source TEXT NOT NULL, assignee TEXT, createdAt DATETIME NOT NULL, updatedAt DATETIME NOT NULL);
            CREATE TABLE taskEntry (id BLOB PRIMARY KEY, taskID BLOB NOT NULL REFERENCES task(id) ON DELETE CASCADE, kind TEXT NOT NULL, at DATETIME NOT NULL);
            INSERT INTO project VALUES (randomblob(16), 'local', '{"local":{"path":"/tmp/local"}}', '2026-11-23 15:00:00.000',
                '{"folder":{"path":"/tmp/local"}}', '["default"]', '[]');
            INSERT INTO project VALUES (randomblob(16), 'remote', '{"ssh":{"host":"build-mac","path":"~/src/remote"}}', '2026-11-23 15:00:00.000',
                '{"repository":{"url":"https://github.com/x/remote"}}', '["default"]', '[]');
            """)
    }
    try old.close()
    let projects = try StudioDatabase(url: url).projects.all()
    let local = try #require(projects.first { $0.name == "local" })
    #expect(local.environment == .local)
    #expect(local.repositories.map(\.name) == ["local"])
    #expect(local.repositories.map(\.source) == [.folder(path: "/tmp/local")])
    #expect(local.repositories.map(\.path) == ["/tmp/local"])
    let remote = try #require(projects.first { $0.name == "remote" })
    #expect(remote.environment == .ssh(host: "build-mac"))
    #expect(remote.repositories.map(\.source) == [.repository(url: "https://github.com/x/remote")])
    #expect(remote.repositories.map(\.path) == ["~/src/remote"])
}

@Test func sshHostDetailsSayWhereEachHostGoes() {
    let config = """
    # comment
    Host build-mac gpu-box
        HostName 10.0.0.5
        User ci
    Host *.internal
        User nobody
    Host db
      HostName=db.example.com
      Port 2222
    Match host x
      User skipped
    """
    let details = ProjectSetupCatalog.sshHostDetails(config: config)
    #expect(details["gpu-box"]?.address == "10.0.0.5" && details["gpu-box"]?.user == "ci" && details["gpu-box"]?.port == nil)
    #expect(details["db"]?.address == "db.example.com" && details["db"]?.port == 2222 && details["db"]?.user == nil)
    #expect(details["*.internal"] == nil)
}

/// Claude Code's servers for the project's folders come in, as do its servers for every project; the project's own
/// config wins over them, and they over VS Code's.
@Test func claudeCodesServersCanBeTakenIntoTheProject() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "mcp-import-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let web = root.appending(path: "web"), api = root.appending(path: "api")
    for folder in [web, api] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data(#"{"mcpServers": {"db": {"command": "db-mcp"}}}"#.utf8).write(to: api.appending(path: ".mcp.json"))
    let claude = root.appending(path: "claude.json")
    try Data("""
    {"mcpServers": {"notes": {"command": "notes-mcp"}},
     "projects": {
       "\(web.path(percentEncoded: false))": {"mcpServers": {"figma": {"type": "http", "url": "https://mcp.figma.com/mcp"}, "db": {"command": "other"}}},
       "/elsewhere": {"mcpServers": {"secret": {"command": "x"}}}
     }}
    """.utf8).write(to: claude)
    let vsCode = root.appending(path: "vscode.json")
    try Data(#"{"servers": {"figma": {"command": "old-figma"}, "files": {"command": "files-mcp"}}}"#.utf8).write(to: vsCode)

    let found = ProjectSetupCatalog.mcpServers(projectFolders: [web, api], claudeConfig: claude, vsCodeConfig: vsCode)
    #expect(found.map(\.config.name) == ["db", "figma", "notes", "files"])
    #expect(found.first { $0.config.name == "db" }?.origin == .project)
    #expect(found.first { $0.config.name == "figma" }?.config.transport == .http(url: "https://mcp.figma.com/mcp", headers: [:]))
    #expect(found.first { $0.config.name == "figma" }?.origin == .claudeCode)
    #expect(found.first { $0.config.name == "notes" }?.origin == .claudeCode)
}

@Test func rolesKeepTheirSkillsInTheProject() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/role-skills-\(UUID().uuidString)"))
    #expect(project.roleSkills.isEmpty)
    project.roleSkills["ops"] = RoleSkills(shared: .picked, picked: ["debugging"],
                                           own: [OwnSkill(name: "ansible-deploy", description: "Rolls out", instructions: "--check first")])
    project.rules = ProjectRules(branch: "feat/{key}", notes: "Run the tests.")
    try projects.update(project)
    let stored = try #require(try projects.all().first { $0.id == project.id })
    #expect(stored.roleSkills == project.roleSkills)
    // Edited rules are kept too.
    #expect(stored.rules == project.rules)
}

@Test func projectsKeepThePacksTheyLink() throws {
    let projects = try StudioDatabase().projects
    var project = try projects.addLocal(folder: URL(filePath: "/tmp/packs-\(UUID().uuidString)"))
    #expect(project.packs.isEmpty)
    project.packs = ["acme", "infra"]
    try projects.update(project)
    #expect(try projects.all().first { $0.id == project.id }?.packs == ["acme", "infra"])
}
