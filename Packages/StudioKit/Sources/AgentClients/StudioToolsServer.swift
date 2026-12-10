import AgentKit
import Foundation

/// AI Studio's tools as an MCP server for an agent's own program — `AIStudio mcp tools` with the conversation's
/// bridge token — said the way each program takes MCP servers: ACP's `session/new`, Claude Code's `--mcp-config`,
/// Codex's `-c mcp_servers…`. So every engine gets the same tools and the same permission gate.
public struct StudioToolsServer: Sendable, Equatable {
    public static let name = "ai-studio"
    /// AI Studio's own executable, which serves `mcp tools`.
    public let executable: String
    public let environment: [String: String]

    public init(executable: String, environment: [String: String]) {
        self.executable = executable
        self.environment = environment
    }

    static let arguments = ["mcp", "tools"]

    /// A tool's name as a step shows it: Claude Code calls MCP tools `mcp__<server>__<tool>`; AI Studio's own read
    /// as themselves, another server's as `server.tool`.
    public static func displayName(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        let parts = name.dropFirst(5).components(separatedBy: "__")
        guard parts.count >= 2 else { return name }
        let tool = parts.dropFirst().joined(separator: "__")
        return parts[0] == Self.name ? tool : "\(parts[0]).\(tool)"
    }

    /// For ACP's `session/new`: a stdio server.
    public var acp: JSONValue {
        .array([.object([
            "name": .string(Self.name),
            "command": .string(executable),
            "args": .array(Self.arguments.map(JSONValue.string)),
            "env": .array(environment.keys.sorted().map { .object(["name": .string($0), "value": .string(environment[$0]!)]) }),
        ])])
    }

    /// Claude Code's `--mcp-config` and its tools let through: AI Studio asks the user itself.
    var claudeOptions: String {
        let config = JSONValue.object(["mcpServers": .object([Self.name: .object([
            "command": .string(executable),
            "args": .array(Self.arguments.map(JSONValue.string)),
            "env": .object(environment.mapValues(JSONValue.string)),
        ])])])
        let json = String(decoding: (try? JSONEncoder().encode(config)) ?? Data(), as: UTF8.self)
        return " --mcp-config \(CodexSession.quote(json)) --allowedTools mcp__\(Self.name)"
    }

    /// Codex's config overrides, TOML values.
    public var codexOptions: String {
        func toml(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let table = "mcp_servers.\(Self.name)"
        let env = environment.keys.sorted().map { "\($0)=\(toml(environment[$0]!))" }.joined(separator: ", ")
        return [
            "\(table).command=\(toml(executable))",
            "\(table).args=[\(Self.arguments.map(toml).joined(separator: ", "))]",
            "\(table).env={\(env)}",
        ].map { " -c " + CodexSession.quote($0) }.joined()
    }
}
