import AgentKit
import Foundation
import Testing
@testable import BuiltinTools

/// A fresh folder in the temporary directory, removed by the caller.
private func scratchFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "studio-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct FileToolTests {
    @Test func readFileNumbersLinesAndReadsASlice() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "notes.txt")
        try "one\ntwo\nthree\nfour".write(to: file, atomically: true, encoding: .utf8)

        let whole = try await ReadFileTool().call(.object(["path": .string(file.path)]))
        #expect(whole.content == "1\tone\n2\ttwo\n3\tthree\n4\tfour")

        let slice = try await ReadFileTool().call(.object(["path": .string(file.path), "offset": .number(2), "limit": .number(2)]))
        #expect(slice.content == "2\ttwo\n3\tthree\n… [1 more lines; read on with offset 4]")
    }

    @Test func readFileExplainsWhatIsWrong() async throws {
        let missing = try await ReadFileTool().call(.object(["path": .string("/nonexistent/file")]))
        #expect(missing.isError)
        let folder = try await ReadFileTool().call(.object(["path": .string("/tmp")]))
        #expect(folder.isError)
    }

    @Test func listFilesMarksFolders() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "Sources"), withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "README.md"))
        try Data().write(to: folder.appending(path: ".hidden"))

        let listing = try await ListFilesTool().call(.object(["path": .string(folder.path)]))
        #expect(listing.content == "README.md\nSources/")
        let all = try await ListFilesTool().call(.object(["path": .string(folder.path), "include_hidden": .bool(true)]))
        #expect(all.content.contains(".hidden"))
    }

    @Test func pathsStartAtHome() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        #expect(resolvePath("~/Documents").path == home + "/Documents")
        #expect(resolvePath("Documents").path == home + "/Documents")
        #expect(resolvePath("/tmp/x").path == "/tmp/x")
    }
}

@Suite struct ShellToolTests {
    @Test func shellAlwaysAsks() {
        #expect(ShellTool().spec.alwaysAsks)
        #expect(ScreenshotTool().spec.alwaysAsks)
        #expect(!ReadFileTool().spec.alwaysAsks)
    }

    @Test func shellReportsOutputAndExitCode() async throws {
        let ok = try await ShellTool().call(.object(["command": .string("echo hello; echo oops >&2"), "directory": .string("/tmp")]))
        #expect(!ok.isError)
        #expect(ok.content.hasPrefix("exit 0\n"))
        #expect(ok.content.contains("hello"))
        #expect(ok.content.contains("oops"))

        let failed = try await ShellTool().call(.object(["command": .string("exit 3")]))
        #expect(failed.isError)
        #expect(failed.content.hasPrefix("exit 3"))
    }

    @Test func aSlowCommandIsStopped() async throws {
        let result = try await ShellTool().call(.object(["command": .string("sleep 30"), "timeout": .number(1)]))
        #expect(result.isError)
        #expect(result.content.contains("stopped after 1 s"))
    }

    @Test func aTimeoutStopsWhatTheCommandStarted() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appending(path: "pid").path
        let result = try await ProcessRunner.run(
            "/bin/sh", ["-c", "sleep 30 & echo $! > '\(pidFile)'; wait"], timeout: .seconds(1)
        )
        #expect(result.timedOut)
        let pid = try #require(Int32(String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        // The group got SIGTERM at the timeout; under load the process may take a moment to go.
        let deadline = ContinuousClock.now + .seconds(3)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) != 0, "the background sleep outlived its shell")
    }

    @Test func cancellingStopsTheCommandAtOnce() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let task = Task { try await ProcessRunner.run("/bin/sh", ["-c", "sleep 30"], timeout: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(clock.now - started < .seconds(5))
    }

    @Test func longOutputKeepsItsStartAndEnd() async throws {
        let result = try await ProcessRunner.run(
            "/bin/sh", ["-c", "echo FIRST; yes middle | head -n 20000; echo LAST"], limit: 2_000
        )
        #expect(result.output.hasPrefix("FIRST"))
        #expect(result.output.hasSuffix("LAST\n"))
        #expect(result.output.contains("bytes of output left out"))
        #expect(result.output.utf8.count < 2_200)
    }

    @Test func clippedOutputFitsTheLimit() {
        #expect(clippedOutput("short") == "short")
        let long = "A" + String(repeating: "x", count: 50_000) + "Z"
        let clipped = clippedOutput(long)
        #expect(clipped.hasPrefix("A") && clipped.hasSuffix("Z"))
        #expect(clipped.contains("30002 bytes of output left out"))
    }

    @Test func everyToolHasAUniqueName() {
        let names = BuiltinTools.all().map(\.spec.name)
        #expect(Set(names).count == names.count)
    }
}
