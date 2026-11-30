import Foundation
import Testing
@testable import Running

/// The commands an entry point's Run, Release and Profile give, run with the real Go toolchain on a module whose
/// main sits two folders below go.mod and reads a file relative to the module root.
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/go") || FileManager.default.isExecutableFile(atPath: "/usr/local/go/bin/go")))
struct EntryCommandsTests {
    private func module() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "gomod-\(UUID().uuidString)")
        let main = root.appending(path: "cmd/server")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try Data("module example.com/demo\n\ngo 1.22\n".utf8).write(to: root.appending(path: "go.mod"))
        try Data("from the module root\n".utf8).write(to: root.appending(path: "config.txt"))
        try Data("""
            package main

            import (
            \t"fmt"
            \t"os"
            )

            func main() {
            \tdata, err := os.ReadFile("config.txt")
            \tif err != nil {
            \t\tpanic(err)
            \t}
            \tfmt.Print(string(data))
            }

            """.utf8).write(to: main.appending(path: "main.go"))
        return root
    }

    private func shell(_ command: String, in folder: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-l", "-c", command]
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test func runReleaseAndProfileWorkFromTheModuleRoot() throws {
        let root = try module()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "cmd/server")
        let entry = try #require(EntryPoints.find(fileName: "main.go", text: try String(contentsOf: folder.appending(path: "main.go"), encoding: .utf8)).first)

        let run = try #require(entry.runConfiguration(folder: folder.path, file: "main.go")?.steps.first?.command)
        let ran = try shell(run, in: folder)
        #expect(ran.status == 0 && ran.output.contains("from the module root"), "\(ran.output)")

        let release = try #require(entry.releaseConfiguration(folder: folder.path, file: "main.go")?.steps.first?.command)
        let released = try shell(release, in: folder)
        #expect(released.status == 0 && released.output.contains("from the module root"), "\(released.output)")

        let profile = try #require(entry.profileConfiguration(folder: folder.path, file: "main.go")?.steps.first?.command)
        let profiled = try shell(profile, in: folder)
        #expect(profiled.status == 0, "\(profiled.output)")
        #expect(profiled.output.contains("from the module root"))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: ".go-profile/cpu.pprof").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ais_profile_test.go").path), "the project's files stay untouched")
    }
}
