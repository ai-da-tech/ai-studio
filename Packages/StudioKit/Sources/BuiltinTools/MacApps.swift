import AgentKit
import Foundation
import Synchronization

/// The Mac apps and programs agents started on this Mac with `xcode_run`, with where their output goes, so they
/// can read it and stop them — those only, never another program of the user's.
final class MacApps: Sendable {
    struct Started: Sendable {
        let pid: Int32
        let name: String
        let log: URL
    }

    static let shared = MacApps()
    private let started = Mutex<[Int32: Started]>([:])

    func add(_ app: Started) { started.withLock { $0[app.pid] = app } }

    /// The one with `pid`, or the latest started still running.
    func find(_ pid: Int32?) -> Started? {
        started.withLock { list in
            if let pid { return list[pid] }
            return list.values.filter { kill($0.pid, 0) == 0 }.max { $0.pid < $1.pid } ?? list.values.max { $0.pid < $1.pid }
        }
    }

    func remove(_ pid: Int32) { _ = started.withLock { $0.removeValue(forKey: pid) } }

    static func isRunning(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// The end of a log, at most `lines` lines.
    static func tail(_ log: URL, lines: Int) -> String {
        guard let data = try? Data(contentsOf: log) else { return "" }
        let text = String(decoding: data.suffix(200_000), as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }
}

/// Builds an Xcode scheme or a Swift package for the Mac and starts it without the debugger: an app opens as a new
/// instance with its output kept in a log, a command-line program runs to its end (or for `wait_seconds`) with its
/// output given. It runs the project's code on the Mac, so it always asks.
struct XcodeRunTool: Tool {
    let tools: XcodeTools

    var spec: ToolSpec {
        ToolSpec(
            name: "xcode_run",
            description: "Build an Xcode scheme or a Swift package for this Mac (as xcode_build, into this task's DerivedData; a project in a sandbox or on an SSH host from a copy of the task's working copy) and start it without the debugger: an app opens as a new instance, its output kept for mac_app_output, mac_app_stop quits it; a command-line program runs with arguments to its end, or for wait_seconds, and its output is given. The user approves every run.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("The folder, .xcworkspace or .xcodeproj; relative to the project's folder, which is the default.")]),
                    "scheme": .object(["type": .string("string"), "description": .string("The scheme or package product; needed only when there are several.")]),
                    "configuration": .object(["type": .string("string"), "description": .string("Debug (the default) or Release.")]),
                    "arguments": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Arguments for the program.")]),
                    "wait_seconds": .object(["type": .string("integer"), "description": .string("For a command-line program: how long it may run, at most 600 (60 by default); it is stopped then.")]),
                ]),
                "required": .array([]),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let built = try await XcodeBuildTool(tools: tools, testing: false).build(arguments, forcing: "mac")
        guard !built.result.isError else { return built.result }
        let products = built.products.path(percentEncoded: false)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: products)) ?? []).sorted()
        let given = arguments["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let app = names.first { $0 == "\(built.scheme).app" } ?? names.first { $0.hasSuffix(".app") }
        if let app {
            let url = built.products.appending(path: app)
            return try await open(url, arguments: given)
        }
        let program = built.products.appending(path: built.scheme).path(percentEncoded: false)
        guard FileManager.default.isExecutableFile(atPath: program) else {
            throw ToolFailure("Built, but \(built.scheme) made no app or program in \(products).")
        }
        let wait = min(max(arguments["wait_seconds"]?.intValue ?? 60, 1), 600)
        let ran = try await ProcessRunner.run(program, given, in: URL(fileURLWithPath: products), timeout: .seconds(wait), limit: 200_000)
        let ending = ran.timedOut ? "It was still running after \(wait) s and was stopped." : "It exited with status \(ran.status)."
        return ToolResult("Ran \(built.scheme). \(ending)\n" + clippedOutput(ran.output), isError: !ran.timedOut && ran.status != 0)
    }

    /// Opens the app as a new instance, its standard output and error in a log, and finds its process.
    func open(_ app: URL, arguments: [String]) async throws -> ToolResult {
        let bundle = Bundle(url: app)
        guard let executable = bundle?.executableURL?.path(percentEncoded: false) else { throw ToolFailure("\(app.lastPathComponent) has no program to start.") }
        let logs = URL.applicationSupportDirectory.appending(path: "AI Studio/Logs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appending(path: "\(app.deletingPathExtension().lastPathComponent)-\(UUID().uuidString.prefix(6)).log")
        FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
        let before = Set(await Self.pids(of: executable))
        var command = ["-n", "--stdout", log.path(percentEncoded: false), "--stderr", log.path(percentEncoded: false), app.path(percentEncoded: false)]
        if !arguments.isEmpty { command += ["--args"] + arguments }
        let opened = try await ProcessRunner.run("/usr/bin/open", command, in: app.deletingLastPathComponent(), timeout: .seconds(60))
        guard opened.status == 0 else { throw ToolFailure("Couldn’t open \(app.lastPathComponent): \(opened.output)") }
        var pid: Int32?
        for _ in 0..<40 where pid == nil {
            try await Task.sleep(for: .milliseconds(250))
            pid = await Self.pids(of: executable).first { !before.contains($0) }
        }
        guard let pid else { return ToolResult("Opened \(app.lastPathComponent), but its process wasn’t found; it may have quit at once.\n" + MacApps.tail(log, lines: 40), isError: true) }
        let name = app.deletingPathExtension().lastPathComponent
        MacApps.shared.add(.init(pid: pid, name: name, log: log))
        try await Task.sleep(for: .seconds(2))
        let state = MacApps.isRunning(pid) ? "is running" : "has already quit"
        let output = MacApps.tail(log, lines: 30)
        return ToolResult("\(name) \(state) — process \(pid)" + (bundle?.bundleIdentifier.map { ", bundle ID \($0)" } ?? "") + ". mac_app_output reads what it prints, mac_app_stop quits it."
                          + (output.isEmpty ? "" : "\nOutput so far:\n" + output))
    }

    /// The processes running the program, by its path as given or with its links resolved (`/var` is
    /// `/private/var`); anywhere in the command, as a script's interpreter comes first.
    static func pids(of executable: String) async -> [Int32] {
        let real = realpath(executable, nil).map { defer { free($0) }; return String(cString: $0) } ?? executable
        var found: Set<Int32> = []
        for path in Set([executable, real]) {
            let result = try? await ProcessRunner.run("/usr/bin/pgrep", ["-f", NSRegularExpression.escapedPattern(for: path)], in: URL(fileURLWithPath: "/"), timeout: .seconds(10))
            found.formUnion((result?.output ?? "").split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) })
        }
        return found.filter { $0 != getpid() }.sorted()
    }
}

struct MacAppOutputTool: Tool {
    let spec = ToolSpec(
        name: "mac_app_output",
        description: "Read what an app or program started with xcode_run printed: the end of its output, and whether it still runs. The latest one when no pid is given.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "pid": .object(["type": .string("integer"), "description": .string("Its process, as xcode_run gave it.")]),
                "lines": .object(["type": .string("integer"), "description": .string("How many lines from the end, at most 2000 (200 by default).")]),
            ]),
            "required": .array([]),
        ]),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let app = MacApps.shared.find(arguments["pid"]?.intValue.map(Int32.init)) else { return ToolResult("No app was started with xcode_run.", isError: true) }
        let lines = min(max(arguments["lines"]?.intValue ?? 200, 1), 2000)
        let output = MacApps.tail(app.log, lines: lines)
        return ToolResult("\(app.name) (process \(app.pid)) \(MacApps.isRunning(app.pid) ? "is running" : "has quit").\n" + (output.isEmpty ? "It has printed nothing." : output))
    }
}

struct MacAppStopTool: Tool {
    let spec = ToolSpec(
        name: "mac_app_stop",
        description: "Quit an app started with xcode_run (the latest when no pid is given); only those, never another program.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object(["pid": .object(["type": .string("integer"), "description": .string("Its process, as xcode_run gave it.")])]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let app = MacApps.shared.find(arguments["pid"]?.intValue.map(Int32.init)) else { return ToolResult("No app was started with xcode_run.", isError: true) }
        guard MacApps.isRunning(app.pid) else {
            MacApps.shared.remove(app.pid)
            return ToolResult("\(app.name) (process \(app.pid)) has already quit.")
        }
        kill(app.pid, SIGTERM)
        for _ in 0..<20 where MacApps.isRunning(app.pid) { try await Task.sleep(for: .milliseconds(250)) }
        if MacApps.isRunning(app.pid) { kill(app.pid, SIGKILL) }
        MacApps.shared.remove(app.pid)
        return ToolResult("Quit \(app.name) (process \(app.pid)).\n" + MacApps.tail(app.log, lines: 20))
    }
}
