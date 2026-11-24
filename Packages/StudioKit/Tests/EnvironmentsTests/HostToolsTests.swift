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
    #expect(Array(arguments.suffix(3)) == ["build-mac", "--", "sh -lc 'cd '\\''/a b'\\'' && make test'"])
}

@Test func sandboxCommandsGoThroughSbxExec() {
    #expect(SandboxHost(name: "ai-studio-x").arguments(for: "ls") == ["exec", "ai-studio-x", "sh", "-lc", "ls"])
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
