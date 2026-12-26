@testable import Environments
import BuiltinTools
import Foundation
import Store
import Testing

@Test func daemonStatusFromJSON() {
    #expect(DockerSandboxes.parseDaemonStatus(Data(#"{"status": "running", "socket": "/x"}"#.utf8)) == .running)
    #expect(DockerSandboxes.parseDaemonStatus(Data(#"{"status": "stopped"}"#.utf8)) == .stopped(detail: "stopped"))
    if case .stopped = DockerSandboxes.parseDaemonStatus(Data("garbage".utf8)) {} else { Issue.record("garbage should read as stopped") }
    // sbx 0.54 prints a box after the JSON when an update is out.
    let banner = """
    {
      "status": "running",
      "socket": "/Users/me/sandboxd.sock {x}"
    }

    ╭──────────────────────────────╮
    │ Docker Sandboxes Update Available │
    │ v0.54.0 → v0.55.0 [notes] │
    ╰──────────────────────────────╯
    """
    #expect(DockerSandboxes.parseDaemonStatus(DockerSandboxes.jsonPart(of: banner)) == .running)
    #expect(DockerSandboxes.jsonPart(of: "Note: x\n[{\"name\": \"a]\"}]\nUpdate [now]") == Data(#"[{"name": "a]"}]"#.utf8))
    // Its log lines come first on the same output.
    let logged = #"{"time":"2026-12-05T13:01:02+03:00","level":"WARN","msg":"token refresh rejected","error":"x \"y\""}"# + "\n" + #"{"status": "running"}"#
    #expect(DockerSandboxes.parseDaemonStatus(DockerSandboxes.jsonPart(of: logged)) == .running)
}

/// A failure says what sbx said went wrong, past its log lines, and knows a lost Docker sign-in.
@Test func failuresSkipSbxsLogLines() {
    let output = #"{"time":"2026-12-05T13:04:22+03:00","level":"WARN","msg":"token refresh rejected"}"# + "\n"
        + "WARN: token refresh rejected by auth server\nerror: not signed in to Docker\n  try: sbx login\n"
    let failure = DockerSandboxes.Failure(output: output)
    #expect(failure.errorDescription == "error: not signed in to Docker\ntry: sbx login")
    #expect(failure.needsLogin)
    #expect(!DockerSandboxes.Failure(output: "error: no such sandbox").needsLogin)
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
    let folder = Project(name: "a", repositories: [ProjectRepository(name: "a", source: .folder(path: "/tmp/a"), path: "/tmp/a")], environment: .sandbox(kit: ""))
    #expect(ProjectSandbox(project: folder).kit == "shell")
    #expect(ProjectSandbox(project: folder).hostFolders.map(\.path) == ["/tmp/a"])
    let repo = Project(name: "b", repositories: [
        ProjectRepository(name: "b", source: .repository(url: "https://github.com/x/b"), path: ""),
        ProjectRepository(name: "docs", source: .folder(path: "/tmp/docs"), path: "/tmp/docs"),
    ], environment: .sandbox(kit: "claude"))
    #expect(ProjectSandbox(project: repo).kit == "claude")
    let folders = ProjectSandbox(project: repo).hostFolders.map(\.path)
    #expect(folders.count == 2)
    #expect(folders[0].contains("AI Studio/Checkouts/ai-studio-b-") && folders[0].hasSuffix("/b"))
    #expect(folders[1] == "/tmp/docs")
}

/// A file past the command line's limit goes into a real sandbox and comes back the same, when
/// `STUDIO_SBX_SANDBOX` names one.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SBX_SANDBOX"] != nil), .timeLimit(.minutes(3)))
func aLargeFileGoesIntoTheSandboxWhole() async throws {
    let host = SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_SBX_SANDBOX"]!)
    var data = Data(count: 3_000_000)
    for index in data.indices { data[index] = UInt8.random(in: 0...255) }
    let path = "/tmp/studio-large-\(UUID().uuidString)/file.bin"
    try await host.write(data, to: path)
    #expect(try await host.read(path) == data)
}

/// The kits AI Studio carries are the repository's kits/, byte for byte (scripts/embed-kits.py).
@Test func theCarriedKitsAreTheRepositorys() throws {
    let kits = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../kits").standardized
    let names = try FileManager.default.contentsOfDirectory(atPath: kits.path(percentEncoded: false)).filter { !$0.hasPrefix(".") }.sorted()
    #expect(names == SandboxKits.files.keys.sorted())
    #expect(Set(names) == Set(SandboxKits.all.map(\.name)))
    for name in names {
        for file in try FileManager.default.contentsOfDirectory(atPath: kits.appending(path: name).path(percentEncoded: false)) {
            #expect(SandboxKits.files[name]?[file] == (try String(contentsOf: kits.appending(path: "\(name)/\(file)"), encoding: .utf8)), "\(name)/\(file) differs: run scripts/embed-kits.py")
        }
    }
}

@Test func aProjectGetsTheKitsItsFilesNeed() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "kits-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    // A monorepo's service four folders down counts.
    for path in ["apps/backend/iam/go.mod", "web/package.json", "tools/crate/Cargo.toml", "node_modules/x/setup.py", "lib/Package.swift"] {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: file, atomically: true, encoding: .utf8)
    }
    #expect(SandboxKits.needed(in: [root]).map(\.name) == ["go", "node", "native", "rust", "swift"])
    // An app's Swift files alone don't call for the kit: it builds on the Mac.
    let app = FileManager.default.temporaryDirectory.appending(path: "kits-app-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: app) }
    try FileManager.default.createDirectory(at: app.appending(path: "App"), withIntermediateDirectories: true)
    try "".write(to: app.appending(path: "App/ContentView.swift"), atomically: true, encoding: .utf8)
    #expect(SandboxKits.needed(in: [app]).isEmpty)
    let written = try SandboxKits.install(SandboxKits.needed(in: [root]), into: root.appending(path: "out"))
    #expect(FileManager.default.fileExists(atPath: written[0].appending(path: "go.dockerfile").path(percentEncoded: false)))
    #expect(!DockerSandboxes.pathWithoutDocker.split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/docker") })
}

/// A project's sandbox made by AI Studio with the kits its files need, when `STUDIO_KIT_CREATE` is set: its
/// toolchains are there, then it is removed.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_KIT_CREATE"] != nil), .timeLimit(.minutes(40)))
func aProjectsSandboxComesWithItsKits() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kit-project-\(UUID().uuidString.prefix(6))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try "module probe\n\ngo 1.22\n".write(to: folder.appending(path: "go.mod"), atomically: true, encoding: .utf8)
    try "print('hi')\n".write(to: folder.appending(path: "tool.py"), atomically: true, encoding: .utf8)
    let database = try StudioDatabase()
    var project = try database.projects.addLocal(folder: folder)
    project.environment = .sandbox(kit: "shell")
    let sandbox = ProjectSandbox(project: project)
    try await sandbox.create()
    do {
        let tools = try await sandbox.exec(["sh", "-lc", "go version && dlv version | head -1 && ls /usr/local/lib/ai-studio"], timeout: .seconds(120))
        #expect(tools.contains("go version") && tools.contains("Delve") && tools.contains("debugpy"), "\(tools)")
    } catch {
        Issue.record(error)
    }
    try await sandbox.remove()
}

/// A kit's tag is the one `scripts/kit-tag.py` gives `scripts/publish-kits.sh`.
@Test func publishedKitsAreTheOnesCarried() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardized
    for kit in SandboxKits.all {
        let result = try await ProcessRunner.run("/usr/bin/python3", [root.appending(path: "scripts/kit-tag.py").path(percentEncoded: false), kit.name], timeout: .seconds(30))
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == SandboxKits.tag(kit), "\(kit.name)")
    }
    let go = try #require(SandboxKits.all.first { $0.name == "go" })
    #expect(SandboxKits.reference(go) == "docker.io/rtm00/ai-studio-go:\(SandboxKits.tag(go))")
}

/// A published kit is downloaded; one that isn't is built from its files.
@Test func aSandboxGetsPublishedKitsAndBuildsTheRest() async throws {
    let kits = SandboxKits.all.filter { ["go", "node"].contains($0.name) }
    let root = FileManager.default.temporaryDirectory.appending(path: "kits-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: root) }
    let sources = try await SandboxKits.sources(for: kits) { $0.name == "go" }
    #expect(sources.count == 2)
    #expect(sources[0] == SandboxKits.reference(kits[0]))
    #expect(sources[1].hasSuffix("/AI Studio/kits/node/"))
}

/// Quitting stops AI Studio's running sandboxes and sbx's kit builder; nothing else.
@Test func quittingStopsOnlyAIStudiosOwn() {
    let sandboxes = Data(#"[{"name": "ai-studio-app-1", "status": "running"}, {"name": "ai-studio-old-2", "status": "stopped"}, {"name": "sbx-kit-builder", "status": "running"}, {"name": "mine", "status": "running"}]"#.utf8)
    #expect(IsolatedPlaces.sandboxesToStop(inList: sandboxes) == ["ai-studio-app-1", "sbx-kit-builder"])
}

/// Stops this Mac's AI Studio sandboxes for real, when `STUDIO_STOP_LIVE` is set.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_STOP_LIVE"] != nil), .timeLimit(.minutes(2)))
func everythingOfAIStudiosStops() async throws {
    await IsolatedPlaces.stopAll()
    let sandboxes = try await DockerSandboxes.json(["ls", "--json"])
    #expect(IsolatedPlaces.sandboxesToStop(inList: sandboxes).isEmpty)
}

@Test func engineStartupChoicesAreIndependent() throws {
    let name = "engine-test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    for engine in EngineStartup.allCases { #expect(!engine.automatic(in: defaults)) }
    for key in ["DockerEngineStartsWithStudio", "DockerIntelEngineStartsWithStudio", "sandboxes.startAtLaunch"] {
        defaults.set(true, forKey: key)
    }
    for engine in EngineStartup.allCases {
        #expect(!engine.allowsStart(manual: false, quitting: false, defaults: defaults))
        #expect(engine.allowsStart(manual: true, quitting: false, defaults: defaults))
        defaults.set(true, forKey: engine.rawValue)
        #expect(engine.allowsStart(manual: false, quitting: false, defaults: defaults))
        #expect(!engine.allowsStart(manual: true, quitting: true, defaults: defaults))
        #expect(!engine.allowsStart(manual: false, quitting: true, defaults: defaults))
        for other in EngineStartup.allCases where other != engine { #expect(!other.automatic(in: defaults)) }
        defaults.set(false, forKey: engine.rawValue)
    }
}

@Test func shutdownPreservesOtherSandboxWorkloads() {
    #expect(IsolatedPlaces.mayStopDaemon(Data("[]".utf8)))
    #expect(IsolatedPlaces.mayStopDaemon(Data(#"[{"name":"ai-studio-test","status":"running"},{"name":"personal","status":"stopped"}]"#.utf8)))
    #expect(!IsolatedPlaces.mayStopDaemon(Data(#"[{"name":"personal","status":"running"}]"#.utf8)))
    #expect(!IsolatedPlaces.mayStopDaemon(Data("unknown".utf8)))
}

@Test func agentSandboxesOfAKit() {
    let list = Data(#"[{"name": "ai-studio-a-1-kiro"}, {"name": "ai-studio-a-1"}, {"name": "ai-studio-b-2-kiro"}, {"name": "ai-studio-claude-login"}, {"name": "other-kiro"}]"#.utf8)
    #expect(DockerSandboxes.agentSandboxes(kit: "kiro", inList: list) == ["ai-studio-a-1-kiro", "ai-studio-b-2-kiro"])
    let withLogin = Data(#"[{"name": "ai-studio-kiro-login"}, {"name": "ai-studio-a-1-kiro"}]"#.utf8)
    #expect(DockerSandboxes.agentSandboxes(kit: "kiro", inList: withLogin) == ["ai-studio-a-1-kiro", "ai-studio-kiro-login"])
    #expect(DockerSandboxes.agentSandboxes(kit: "kiro", inList: Data("[]".utf8)).isEmpty)
    #expect(DockerSandboxes.loginSandbox(kit: "kiro") == "ai-studio-kiro-login")
}

@Test func kiroWhoamiTellsSignedInOrNot() {
    #expect(DockerSandboxes.kiroSignedIn(status: 0, output: "Logged in with Builder ID") == true)
    #expect(DockerSandboxes.kiroSignedIn(status: 1, output: "Not logged in") == false)
    #expect(DockerSandboxes.kiroSignedIn(status: 0, output: "Not logged in") == false)
    #expect(DockerSandboxes.kiroSignedIn(status: 127, output: "kiro-cli: command not found") == nil)
}

@Test func sandboxFileFramingRejectsClippedPayloads() throws {
    let start = "Starting\n:studio-file:\r\n"
    let end = "\n:studio-end:\nDone"
    #expect(try SandboxHost.decodeFile(start + end, path: "empty").isEmpty)
    #expect(try SandboxHost.decodeFile(start + "YWJj\r\nZGVm" + end, path: "ok") == Data("abcdef".utf8))
    for payload in [start + "YWJj\n… [20 bytes of output left out] …\nZGVm" + end, start + "YWJj", "YWJj" + end] {
        #expect(throws: HostFailure.self) { try SandboxHost.decodeFile(payload, path: "partial") }
    }
}

@Test func diagnosticsDistinguishMissingDataAndUnhealthyContainers() {
    let report = SandboxDiagnostics("""
    ram 100 8
    disk 1000 500
    dockerDisk 0 0
    engine 29.10
    compose 5.8
    container|abc|done|exited|Exited (0) 1 hour ago|
    container|def|service|running|Up 2 minutes (unhealthy)|127.0.0.1:8000->80/tcp
    listed
    """)
    #expect(report.memory?.low == true && report.memory?.available == 8192)
    #expect(report.disk?.low == false && report.dockerDisk == nil)
    #expect(report.engine == "29.10" && report.compose == "5.8")
    #expect(report.listed && report.containers.map(\.attention) == [true, false])
    #expect(report.containers.first?.name == "service")
    #expect(!SandboxDiagnostics("").listed)
}
