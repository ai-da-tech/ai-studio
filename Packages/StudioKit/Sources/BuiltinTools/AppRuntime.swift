import AgentKit
import AppKit
import ApplicationServices

public struct AppRuntime: Sendable, Codable {
    public let pid: Int32
    public let cpuPercent: Double
    public let residentBytes: Int64
    public let parentPID: Int32
    public let elapsed: String
    /// Shared report fields, as in ArtifactInspection. Absent in reports saved before they existed.
    public private(set) var scope: String?
    public private(set) var limitations: [String]?

    public static func sample(pid: Int32) async throws -> Self {
        guard pid > 0 else { throw ToolFailure("Expected a positive process ID.") }
        let result = try await ProcessRunner.run("/bin/ps", ["-p", String(pid), "-o", "%cpu=,rss=,ppid=,etime="],
                                                 environment: ["LC_ALL": "C"], timeout: .seconds(5))
        let fields = result.output.split(whereSeparator: \.isWhitespace)
        guard result.status == 0, fields.count == 4, let parent = Int32(fields[2]), let cpu = Double(fields[0]),
              let kb = Int64(fields[1]), kb >= 0, kb <= Int64.max / 1024 else {
            throw ToolFailure("Process statistics unavailable.")
        }
        return Self(pid: pid, cpuPercent: cpu, residentBytes: kb * 1024,
                    parentPID: parent, elapsed: String(fields[3]),
                    scope: "liveProcess", limitations: ["pointInTimeSample"])
    }

    /// Keep inspector references local so a snapshot cannot redirect a pending agent action.
    public static func windows(pid: Int32) async throws -> [AppWindowSnapshot] {
        try AppWindows.requireAccess()
        return try await AppWindows.speaking(to: .object(["app": .string(String(pid))])) { app in
            guard app.processIdentifier == pid else { throw ToolFailure("Application exited.") }
            let root = AppWindows.element(app)
            // Some SwiftUI apps expose a focused window even when AXWindows is empty.
            let listed = AppWindows.attribute(root, kAXWindowsAttribute) as? [AXUIElement]
            var windows = listed ?? []
            if windows.isEmpty, let focused = try? AppWindows.window(of: app, titled: nil) {
                windows = [focused]
            }
            if listed == nil && windows.isEmpty { throw ToolFailure("Windows unavailable.") }
            var count = 0
            var refs: [Int: AXUIElement] = [:]
            var page = try AXPage()
            return windows.prefix(50).map { window in
                let title = AppWindows.attribute(window, kAXTitleAttribute) as? String ?? ""
                guard count < AXTree.limit else { return AppWindowSnapshot(title: title, tree: "…") }
                let tree = AXTree.read(window, page: &page, count: &count, refs: &refs)
                let lines = AXTree.lines(tree).joined(separator: "\n")
                return AppWindowSnapshot(title: title, tree: clippedOutput(lines) + (count >= AXTree.limit ? "\n…" : ""))
            }
        }
    }
}

public struct AppWindowSnapshot: Sendable, Codable {
    public let title: String
    public let tree: String
}

struct AppUsageTool: Tool {
    let spec = ToolSpec(name: "app_usage",
                        description: "Sample CPU percentage and resident bytes for one running Mac application, excluding child processes.",
                        inputSchema: schema([AppWindows.appProperty], required: ["app"]), risk: .read)

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let pid = try AppWindows.app(arguments).processIdentifier
        let sample = try await AppRuntime.sample(pid: pid)
        return ToolResult(String(decoding: try JSONEncoder().encode(sample), as: UTF8.self))
    }
}
