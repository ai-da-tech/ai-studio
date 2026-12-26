import AgentKit
@testable import Environments
import Foundation
import Testing

private func folder() throws -> URL {
    let url = URL.temporaryDirectory.appending(path: "host-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url.appending(path: "src"), withIntermediateDirectories: true)
    try "let a = 1\nlet b = 2\n".write(to: url.appending(path: "src/main.swift"), atomically: true, encoding: .utf8)
    return url
}

private func tools(at root: URL) -> [String: any AgentKit.Tool] {
    let set = HostTools(host: LocalHost(), place: .local, folders: [root.path(percentEncoded: false)])
    return Dictionary(uniqueKeysWithValues: set.all.map { ($0.spec.name, $0) })
}

@Test func agentsReadListWriteAndEditThroughTheHost() async throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let tool = tools(at: root)
    #expect(try await tool["list_files"]!.call(.object([:])).content == "src/")
    #expect(try await tool["read_file"]!.call(.object(["path": .string("src/main.swift")])).content == "1\tlet a = 1\n2\tlet b = 2\n3\t")
    _ = try await tool["edit_file"]!.call(.object(["path": .string("src/main.swift"), "old_text": .string("let b = 2"), "new_text": .string("let b = 3")]))
    _ = try await tool["write_file"]!.call(.object(["path": .string("docs/notes.md"), "content": .string("# Notes")]))
    #expect(try String(contentsOf: root.appending(path: "src/main.swift"), encoding: .utf8) == "let a = 1\nlet b = 3\n")
    #expect(try String(contentsOf: root.appending(path: "docs/notes.md"), encoding: .utf8) == "# Notes")
    let shell = try await tool["shell"]!.call(.object(["command": .string("ls src && exit 3")]))
    #expect(shell.content.contains("main.swift"))
    #expect(shell.content.contains("[exit status 3]"))
    #expect(shell.isError)
}

@Test func risksDependOnWhereTheProjectIs() {
    let local = HostTools(host: LocalHost(), place: .local, folders: ["/p"]).all.first { $0.spec.name == "shell" }!.spec
    #expect(local.risk == .external && local.alwaysAsks)
    let sandbox = HostTools(host: SandboxHost(name: "s"), place: .sandbox, folders: ["/p"]).all.first { $0.spec.name == "shell" }!.spec
    #expect(sandbox.risk == .write && !sandbox.alwaysAsks)
    let names = Set(HostTools(host: LocalHost(), place: .local, folders: []).all.map(\.spec.name))
    #expect(names == HostTools.names)
}

@Test func editsRefuseWhatIsMissingOrAmbiguous() throws {
    #expect(throws: HostFailure.self) { try FileEdit.replace("x", with: "y", in: "abc") }
    #expect(throws: HostFailure.self) { try FileEdit.replace("a", with: "y", in: "a a") }
    #expect(throws: HostFailure.self) { try FileEdit.replace("", with: "y", in: "a") }
    #expect(try FileEdit.replace("b", with: "B", in: "abc") == "aBc")
}

@Test func pathsStartAtTheMainRepository() {
    let set = HostTools(host: SSHHost(host: "build"), place: .ssh, folders: ["~/src/app", "~/src/lib"])
    #expect(set.resolve("Makefile") == "~/src/app/Makefile")
    #expect(set.resolve("/etc/hosts") == "/etc/hosts")
    #expect(set.resolve(".") == "~/src/app")
}

@Test func sshKeepsOneQuietConnectionAndQuotesTheCommand() {
    let arguments = SSHHost(host: "build-mac").arguments(for: "cd '/a b' && make test")
    #expect(arguments.contains("BatchMode=yes"))
    #expect(arguments.contains("ControlMaster=auto"))
    // A Unix socket's path may hold 104 bytes; ssh adds a dot and 16 characters to it while connecting.
    let socket = arguments.first { $0.hasPrefix("ControlPath=") }!.dropFirst("ControlPath=".count)
    let expanded = socket.replacingOccurrences(of: "~", with: NSHomeDirectory()).replacingOccurrences(of: "%C", with: String(repeating: "x", count: 40))
    #expect(expanded.utf8.count + 17 < 104)
    #expect(Array(arguments.suffix(3)) == ["build-mac", "--", "sh -lc " + Shell.quote(Shell.toolPath + "cd '/a b' && make test")])
}

@Test func sandboxCommandsGoThroughSbxExec() {
    #expect(SandboxHost(name: "ai-studio-x").arguments(for: "ls") == ["exec", "ai-studio-x", "sh", "-lc", Shell.toolPath + "ls"])
}

@Test func listingsPutFoldersFirst() {
    #expect(Shell.parseListing("b.txt\nsrc/\n.git/\nA.md\n") == [".git/", "src/", "A.md", "b.txt"])
}

@Test func theShellListingWorksLocally() async throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    try "x".write(to: root.appending(path: ".hidden"), atomically: true, encoding: .utf8)
    let output = try await LocalHost().run(Shell.listing(root.path(percentEncoded: false)), in: "/", timeout: .seconds(10)).output
    #expect(Shell.parseListing(output) == ["src/", ".hidden"])
}

/// A real Docker Sandbox, when `SANDBOX_LIVE_NAME` names it and `SANDBOX_LIVE_FOLDER` its workspace; skipped
/// otherwise. Writes only under /tmp inside the sandbox.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SANDBOX_LIVE_NAME"] != nil))
func aRealSandboxRunsListsReadsAndWrites() async throws {
    let environment = ProcessInfo.processInfo.environment
    let host = SandboxHost(name: try #require(environment["SANDBOX_LIVE_NAME"]))
    let folder = try #require(environment["SANDBOX_LIVE_FOLDER"])
    let entries = try await host.list(folder)
    #expect(!entries.isEmpty)
    let run = try await host.run("git status --porcelain && pwd", in: folder, timeout: .seconds(120))
    #expect(run.status == 0)
    #expect(run.output.contains(folder))
    let text = "written by AI Studio's test — ünïcødé\nline 2\n"
    try await host.write(Data(text.utf8), to: "/tmp/ai-studio-check/note.txt")
    #expect(String(decoding: try await host.read("/tmp/ai-studio-check/note.txt"), as: UTF8.self) == text)
    let directory = "/tmp/ai-studio-check"
    let note = directory + "/note.txt"
    let batch = await DiscoveryBatch(on: host, files: [note, note + ".missing"], directories: [directory])
    #expect(await batch.read(note) == Data(text.utf8))
    #expect(await batch.read(note + ".missing") == nil)
    #expect(await batch.list(directory).contains("note.txt"))
    let tools = Dictionary(uniqueKeysWithValues: HostTools(host: host, place: .sandbox, folders: [folder]).all.map { ($0.spec.name, $0) })
    _ = try await tools["edit_file"]!.call(.object(["path": .string("/tmp/ai-studio-check/note.txt"), "old_text": .string("line 2"), "new_text": .string("line two")]))
    #expect(String(decoding: try await host.read("/tmp/ai-studio-check/note.txt"), as: UTF8.self).contains("line two"))
}

/// A real SSH host, when `SSH_LIVE_HOST` names it (`user@host` works); skipped otherwise. Writes only under
/// /tmp/ai-studio-check on the host and removes it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SSH_LIVE_HOST"] != nil))
func aRealSSHHostRunsListsReadsAndWrites() async throws {
    let host = SSHHost(host: try #require(ProcessInfo.processInfo.environment["SSH_LIVE_HOST"]))
    let home = try await host.run("printf %s \"$HOME\"", in: "/", timeout: .seconds(120)).output
    #expect(home.hasPrefix("/"))
    let entries = try await host.list(home)
    #expect(!entries.isEmpty)
    let text = "written by AI Studio's test — ünïcødé\nline 2\n"
    try await host.write(Data(text.utf8), to: "/tmp/ai-studio-check/note.txt")
    #expect(String(decoding: try await host.read("/tmp/ai-studio-check/note.txt"), as: UTF8.self) == text)
    let tools = Dictionary(uniqueKeysWithValues: HostTools(host: host, place: .ssh, folders: ["/tmp/ai-studio-check"]).all.map { ($0.spec.name, $0) })
    _ = try await tools["edit_file"]!.call(.object(["path": .string("note.txt"), "old_text": .string("line 2"), "new_text": .string("line two")]))
    #expect(try await tools["read_file"]!.call(.object(["path": .string("note.txt")])).content.contains("2\tline two"))
    #expect(try await tools["list_files"]!.call(.object([:])).content == "note.txt")
    let cleanup = try await host.run("rm -rf /tmp/ai-studio-check", in: "/tmp", timeout: .seconds(120))
    #expect(cleanup.status == 0)
    print("ssh home: \(home); entries: \(entries.prefix(5))")
}

@Suite struct ProjectInstructionsTests {
    @Test func agentsFileComesFirstAndClaudeFileStandsIn() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "instructions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appending(path: "app"), other = root.appending(path: "lib"), bare = root.appending(path: "docs")
        for folder in [main, other, bare] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try "Use Swift 6.".write(to: main.appending(path: "AGENTS.md"), atomically: true, encoding: .utf8)
        try "Old rules.".write(to: main.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
        try "Run make test.".write(to: other.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)

        let text = try #require(await ProjectInstructions.load(from: LocalHost(), folders: [main.path, other.path, bare.path]))
        #expect(text.contains("## app/AGENTS.md\n\nUse Swift 6."))
        #expect(!text.contains("Old rules."))
        #expect(text.contains("## lib/CLAUDE.md\n\nRun make test."))
        #expect(!text.contains("docs"))
        #expect(await ProjectInstructions.load(from: LocalHost(), folders: [bare.path]) == nil)
    }
}

@Test func readingPastTheProjectOrItsSecretsAsksFirst() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let tool = tools(at: root)
    func risk(_ name: String, _ path: String) -> ToolRisk { tool[name]!.spec(for: .object(["path": .string(path)])).risk }
    #expect(risk("read_file", "src/main.swift") == .read)
    #expect(risk("read_file", root.appending(path: "src/main.swift").path(percentEncoded: false)) == .read)
    #expect(risk("list_files", ".") == .read)
    #expect(risk("read_file", "~/.ssh/id_ed25519") == .external)
    #expect(risk("read_file", "/etc/hosts") == .external)
    #expect(risk("read_file", "../../etc/hosts") == .external)
    #expect(risk("list_files", "/") == .external)
    #expect(risk("read_file", ".env") == .external)
    // A sandbox holds only the project.
    let sandbox = HostTools(host: LocalHost(), place: .sandbox, folders: ["/project"]).all.first { $0.spec.name == "read_file" }!
    #expect(sandbox.spec(for: .object(["path": .string("/etc/hosts")])).risk == .read)
}

@Test func aModelsOddNumbersDontStopTheApp() async throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let read = tools(at: root)["read_file"]!
    for (offset, limit) in [(1.0, -5.0), (-1e300, 1e300), (1e300, 2.0), (2.0, .nan)] {
        _ = try await read.call(.object(["path": .string("src/main.swift"), "offset": .number(offset), "limit": .number(limit)]))
    }
}

@Test func aMinifiedOrHugeFileIsReadInPagesThatFit() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "pages-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let long = String(repeating: "x", count: 5_000)
    try (["short", long] + Array(repeating: String(repeating: "y", count: 1_000), count: 200)).joined(separator: "\n")
        .write(to: root.appending(path: "big.js"), atomically: true, encoding: .utf8)
    let read = try await tools(at: root)["read_file"]!.call(.object(["path": .string("big.js")])).content
    #expect(read.hasPrefix("1\tshort\n2\t" + String(repeating: "x", count: 2_000) + "… [3000 more characters]"))
    #expect(read.utf8.count < 62_000)
    let next = try #require(read.split(separator: "\n").last)
    #expect(next.hasPrefix("[") && next.contains("read on with offset"))
}
