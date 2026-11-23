import Environments
import Foundation
import Store
import Testing

@Test func daemonStatusFromJSON() {
    #expect(DockerSandboxes.parseDaemonStatus(Data(#"{"status": "running", "socket": "/x"}"#.utf8)) == .running)
    #expect(DockerSandboxes.parseDaemonStatus(Data(#"{"status": "stopped"}"#.utf8)) == .stopped(detail: "stopped"))
    if case .stopped = DockerSandboxes.parseDaemonStatus(Data("garbage".utf8)) {} else { Issue.record("garbage should read as stopped") }
}

@Test func sandboxNamesAreWhatSbxAccepts() throws {
    let id = try #require(UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890"))
    #expect(ProjectSandbox.name(projectName: "t.project", id: id) == "ai-studio-t-project-abcdef")
    #expect(ProjectSandbox.name(projectName: "AI Studio — тест", id: id) == "ai-studio-ai-studio-abcdef")
    #expect(ProjectSandbox.name(projectName: "проект", id: id) == "ai-studio-abcdef")
}

@Test func sandboxStateFromTheList() {
    let list = Data(#"[{"name": "ai-studio-a-1", "agent": "shell", "status": "running"}, {"name": "ai-studio-b-2", "status": "stopped"}]"#.utf8)
    #expect(ProjectSandbox.state(of: "ai-studio-a-1", inList: list) == .running)
    #expect(ProjectSandbox.state(of: "ai-studio-b-2", inList: list) == .stopped)
    #expect(ProjectSandbox.state(of: "ai-studio-c-3", inList: list) == .notCreated)
    #expect(ProjectSandbox.state(of: "x", inList: Data("[]".utf8)) == .notCreated)
}

@Test func kitDefaultsToShell() {
    let folder = Project(name: "a", source: .folder(path: "/tmp/a"), environment: .sandbox(kit: ""))
    #expect(ProjectSandbox(project: folder).kit == "shell")
    #expect(ProjectSandbox(project: folder).hostFolder.path == "/tmp/a")
    let repo = Project(name: "b", source: .repository(url: "https://github.com/x/b"), environment: .sandbox(kit: "claude"))
    #expect(ProjectSandbox(project: repo).kit == "claude")
    #expect(ProjectSandbox(project: repo).hostFolder.path.contains("AI Studio/Checkouts/ai-studio-b-"))
}
