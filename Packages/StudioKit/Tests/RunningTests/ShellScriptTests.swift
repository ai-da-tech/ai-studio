import Foundation
import Testing
@testable import Running

/// Shell scripts as the editor and the run list offer them: found by extension or by their first line, run as
/// programs when executable and by the shell they name otherwise.
struct ShellScriptTests {
    @Test func scriptsAreFoundByExtensionOrByTheirFirstLine() throws {
        let deploy = try #require(EntryPoints.find(fileName: "deploy.sh", text: "#!/bin/bash\nset -e\necho hi\n").first)
        #expect(deploy.line == 1 && deploy.kind == .main && deploy.language == .shell && deploy.title == "deploy.sh")
        // Without a shebang the entry is on the first command, under the comments.
        #expect(EntryPoints.find(fileName: "build.zsh", text: "# Builds it\n\nmake\n").first?.line == 3)
        #expect(EntryPoints.find(fileName: "release", text: "#!/usr/bin/env bash\necho\n").first?.language == .shell)
        #expect(EntryPoints.find(fileName: "release", text: "#!/usr/bin/env python3\nprint()\n").isEmpty)
        #expect(EntryPoints.find(fileName: "README", text: "Read me\n").isEmpty)
    }

    @Test func aFirstLineNamesAShellOrNot() {
        for line in ["#!/bin/sh", "#!/bin/bash", "#! /bin/zsh", "#!/usr/bin/env bash", "#!/usr/bin/env -S bash -e", "#!/bin/sh -e", "#!/opt/homebrew/bin/fish"] {
            #expect(EntryPoints.isShellScript(line), "\(line)")
        }
        for line in ["#!/usr/bin/env node", "#!/usr/bin/python3", "#!/usr/bin/swift", "# bash", "echo sh"] {
            #expect(!EntryPoints.isShellScript(line), "\(line)")
        }
    }

    @Test func runsAsAProgramWhenExecutableAndByItsShellOtherwise() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Not executable, naming zsh: zsh runs it, not bash.
        try Data("#!/bin/zsh\necho \"zsh=${ZSH_VERSION:+yes}\"\n".utf8).write(to: folder.appending(path: "which shell.sh"))
        // Executable: run as itself, from its folder outside a repository.
        let tool = folder.appending(path: "tool.sh")
        try Data("#!/bin/sh\necho \"ran in $(basename \"$(pwd)\")\"\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        // No shebang, not executable: bash.
        try Data("echo \"bash=${BASH_VERSION:+yes}\"\n".utf8).write(to: folder.appending(path: "plain.sh"))

        #expect(try run(EntryPoint.shellScript("which shell.sh"), in: folder) == "zsh=yes")
        #expect(try run(EntryPoint.shellScript("tool.sh"), in: folder) == "ran in \(folder.lastPathComponent)")
        #expect(try run(EntryPoint.shellScript("plain.sh"), in: folder) == "bash=yes")

        // In a repository: from its root, as `bash scripts/where.sh` is typed there.
        let repository = folder.appending(path: "repo")
        let scripts = repository.appending(path: "scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        _ = try run("git init -q", in: repository)
        try Data("echo \"$(basename \"$(pwd)\") $(basename \"$0\")\"\n".utf8).write(to: scripts.appending(path: "where.sh"))
        #expect(try run(EntryPoint.shellScript("where.sh"), in: scripts) == "repo where.sh")
    }

    @Test func theRunListOffersScriptsAtTheTopAndOneFolderDown() {
        let top = RunDiscovery.configurations(file: "setup.sh", place: "", folder: "/w", workspace: "/w", text: nil, siblings: [])
        let scripts = RunDiscovery.configurations(file: "release.sh", place: "scripts", folder: "/w/scripts", workspace: "/w", text: nil, siblings: [])
        let deep = RunDiscovery.configurations(file: "gen.sh", place: "tools/codegen/bin", folder: "/w/tools/codegen/bin", workspace: "/w", text: nil, siblings: [])
        #expect(top.map(\.name) == ["setup.sh"] && top.first?.source == .shell)
        #expect(scripts.first?.steps.first?.folder == "/w/scripts")
        #expect(deep.isEmpty)
        #expect(RunDiscovery.findCommand.contains("-name '*.sh'"))
    }

    private func run(_ command: String, in folder: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
