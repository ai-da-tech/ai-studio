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

@Test func mcpServerNamesComeFromTheMcpServersObject() {
    let config = Data(#"{"mcpServers": {"github": {"command": "x"}, "TalkToFigma": {}}, "other": {}}"#.utf8)
    #expect(ProjectSetupCatalog.mcpServerNames(config: config) == ["TalkToFigma", "github"])
    #expect(ProjectSetupCatalog.mcpServerNames(config: Data("not json".utf8)).isEmpty)
}

@Test func projectsKeepTheirSetup() throws {
    let projects = try StudioDatabase().projects
    let added = try projects.add(Project(
        name: "ai-studio",
        source: .repository(url: "https://github.com/ai-da-tech/ai-studio"),
        environment: .ssh(host: "build-mac", path: "~/src/ai-studio"),
        agentIDs: ["dev", "review"],
        mcpServers: ["github"]
    ))
    #expect(try projects.all() == [added])
    #expect(added.environment.kind == .ssh)
}

@Test func theSameSourceInAnotherEnvironmentIsAnotherProject() throws {
    let projects = try StudioDatabase().projects
    let source = ProjectSource.repository(url: "https://github.com/ai-da-tech/ai-studio")
    let local = try projects.add(Project(name: "ai-studio", source: source, environment: .local(path: "/tmp/ai-studio")))
    let sandbox = try projects.add(Project(name: "ai-studio", source: source, environment: .sandbox(image: "")))
    let again = try projects.add(Project(name: "renamed", source: source, environment: .sandbox(image: "")))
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
