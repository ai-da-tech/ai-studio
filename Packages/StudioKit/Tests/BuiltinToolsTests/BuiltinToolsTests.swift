import Synchronization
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

    @Test func aLongFileIsReadInSlicesOfWholeLines() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "wide.txt")
        // 1,000 lines of 99 characters: some 100 KB in the 2,000 lines a read would otherwise give.
        try (1...1_000).map { _ in String(repeating: "x", count: 99) }.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let read = try await ReadFileTool().call(.object(["path": .string(file.path)]))
        #expect(read.content.utf8.count < ReadFileTool.readLimit + 100)
        let shown = read.content.split(separator: "\n").filter { $0.contains("\t") }.count
        #expect(read.content.hasSuffix("… [\(1_000 - shown) more lines; read on with offset \(shown + 1)]"))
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

/// A calendar in memory, in a fixed time zone.
final class FakeCalendarStore: CalendarStore, @unchecked Sendable {
    var events: [CalendarEvent] = []
    var reminders: [Reminder] = []
    let lock = NSLock()

    func events(from start: Date, to end: Date) async throws -> [CalendarEvent] {
        lock.withLock { events.filter { $0.start < end && $0.end > start } }
    }

    func addEvent(title: String, start: Date, end: Date, isAllDay: Bool, location: String?, notes: String?) async throws -> CalendarEvent {
        let event = CalendarEvent(title: title, start: start, end: end, isAllDay: isAllDay, calendar: "Work", location: location)
        lock.withLock { events.append(event) }
        return event
    }

    func reminders(list: String?) async throws -> [Reminder] {
        lock.withLock { reminders.filter { list == nil || $0.list == list } }
    }

    func addReminder(title: String, due: Date?, list: String?, notes: String?) async throws -> Reminder {
        let reminder = Reminder(id: "r\(reminders.count + 1)", title: title, due: due, list: list ?? "Reminders", notes: notes)
        lock.withLock { reminders.append(reminder) }
        return reminder
    }

    func complete(reminder id: String) async throws -> Reminder {
        try lock.withLock {
            guard let index = reminders.firstIndex(where: { $0.id == id }) else { throw URLError(.fileDoesNotExist) }
            return reminders.remove(at: index)
        }
    }
}

@Suite struct CalendarToolTests {
    let store = FakeCalendarStore()
    var tools: CalendarTools {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return CalendarTools(store: store, calendar: calendar)
    }

    private func tool(_ name: String) throws -> any Tool {
        try #require(tools.all.first { $0.spec.name == name })
    }

    @Test func anEventIsAddedAndListedInTheUsersTime() async throws {
        let added = try await tool("create_event").call(.object([
            "title": .string("Dentist"), "start": .string("2026-12-01T09:30"), "minutes": .number(45), "location": .string("Rua Augusta"),
        ]))
        #expect(added.content == "Added: Tue 2026-12-01 09:30–10:15  Dentist  [Work] @ Rua Augusta")
        _ = try await tool("create_event").call(.object(["title": .string("Holiday"), "start": .string("2026-12-02")]))
        let listed = try await tool("calendar_events").call(.object(["from": .string("2026-12-01"), "days": .number(2)]))
        #expect(listed.content == "Tue 2026-12-01 09:30–10:15  Dentist  [Work] @ Rua Augusta\nWed 2026-12-02 all day  Holiday  [Work]")
        let empty = try await tool("calendar_events").call(.object(["from": .string("2026-12-05")]))
        #expect(empty.content == "No events from Sat 2026-12-05 for 1 day.")
        await #expect(throws: (any Error).self) { try await tool("create_event").call(.object(["title": .string("X"), "start": .string("next week")])) }
    }

    @Test func remindersAreAddedListedAndTickedOff() async throws {
        let added = try await tool("create_reminder").call(.object(["title": .string("Renew passport"), "due": .string("2026-12-10")]))
        #expect(added.content == "Added: r1  Renew passport  [Reminders]  due Thu 2026-12-10 00:00")
        let listed = try await tool("reminders").call(.object([:]))
        #expect(listed.content.hasPrefix("r1  Renew passport"))
        let done = try await tool("complete_reminder").call(.object(["id": .string("r1")]))
        #expect(done.content == "Done: Renew passport")
        #expect(try await tool("reminders").call(.object([:])).content == "No reminders to do.")
    }

    @Test func readingIsFreeAndChangingAsks() throws {
        #expect(try tool("calendar_events").spec.risk == .read)
        #expect(try tool("reminders").spec.risk == .read)
        for name in ["create_event", "create_reminder", "complete_reminder"] {
            #expect(try tool(name).spec.risk == .write)
        }
    }
}

@Test func chatsAskBeforeReadingWhereSecretsLive() {
    let read = ReadFileTool()
    func risk(_ path: String) -> ToolRisk { read.spec(for: .object(["path": .string(path)])).risk }
    #expect(risk("~/.ssh/id_ed25519") == .external)
    #expect(risk("~/.aws/credentials") == .external)
    #expect(risk("~/Library/Keychains/login.keychain-db") == .external)
    #expect(risk("~/Projects/app/.env") == .external)
    #expect(risk("~/Documents/notes.txt") == .read)
    #expect(risk("/etc/hosts") == .read)
    #expect(ListFilesTool().spec(for: .object(["path": .string("~/.config")])).risk == .external)
}

@Test func theShellPrintsAsItRuns() async throws {
    let chunks = Mutex<[String]>([])
    let result = try await ToolProgress.$report.withValue({ chunk in chunks.withLock { $0.append(chunk) } }) {
        try await ShellTool().call(.object(["command": .string("echo first; sleep 0.5; echo second"), "directory": .string("/tmp")]))
    }
    let seen = chunks.withLock { $0 }
    // The first line came on its own, before the second was printed.
    #expect(seen.first == "first\n")
    #expect(seen.joined() == "first\nsecond\n")
    #expect(result.content.hasSuffix("first\nsecond\n"))
}

@Test func liveOutputPreservesSplitUTF8() {
    var buffer = OutputBuffer(limit: 100)
    let sample = "Я€🚀\r\n"
    let output = sample.utf8.map { buffer.liveText(Data([$0])) }.joined()
    #expect(output == sample)
    #expect(buffer.liveText(Data([0xF0])) == "")
    #expect(buffer.liveText(Data(), final: true) == "�")
}
