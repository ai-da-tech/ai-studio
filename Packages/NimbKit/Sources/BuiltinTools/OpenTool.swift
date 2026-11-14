import AgentKit
import Foundation

/// Opens a link, a file or an app.
public struct OpenTool: Tool {
    public let spec = ToolSpec(
        name: "open",
        description: "Open a web link, a file or folder in its default app, or an app by name (such as Safari or Xcode).",
        inputSchema: schema([
            ("target", "string", "A URL (https://…, mailto:…), a path, or an app name.")
        ], required: ["target"]),
        risk: .write
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let target = try arguments.string("target")
        let openArguments: [String]
        if let url = URL(string: target), let scheme = url.scheme, scheme.count > 1 {
            openArguments = [target]
        } else if target.hasPrefix("/") || target.hasPrefix("~") {
            openArguments = [resolvePath(target).path]
        } else {
            openArguments = ["-a", target]
        }
        let result = try await ProcessRunner.run("/usr/bin/open", openArguments, timeout: .seconds(20))
        return result.status == 0
            ? ToolResult("Opened \(target).")
            : ToolResult(result.output.isEmpty ? "Could not open \(target)." : result.output, isError: true)
    }
}
