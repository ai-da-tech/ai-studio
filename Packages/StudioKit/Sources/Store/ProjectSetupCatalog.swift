import Foundation

/// What a new project can be set up with that already exists on this Mac: SSH hosts and MCP servers.
public enum ProjectSetupCatalog {
    /// Hosts named in an SSH config, without wildcard patterns, in file order.
    public static func sshHosts(config: String) -> [String] {
        var hosts: [String] = []
        for line in config.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard words.count > 1, words[0].lowercased() == "host" else { continue }
            for host in words.dropFirst().map(String.init)
            where !host.contains("*") && !host.contains("?") && !host.hasPrefix("!") && !hosts.contains(host) {
                hosts.append(host)
            }
        }
        return hosts
    }

    /// Hosts in `~/.ssh/config`.
    public static func sshHosts() -> [String] {
        let url = URL.homeDirectory.appending(path: ".ssh/config")
        return (try? String(contentsOf: url, encoding: .utf8)).map(sshHosts(config:)) ?? []
    }

    /// Names of the servers in an MCP config's `mcpServers` object, the format of Claude Desktop and `.mcp.json`.
    public static func mcpServerNames(config: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any]
        else { return [] }
        return servers.keys.sorted()
    }

    /// MCP servers configured for Claude Desktop and, when given, in the project folder's `.mcp.json`.
    public static func mcpServers(projectFolder: URL? = nil) -> [MCPServerEntry] {
        var entries: [MCPServerEntry] = []
        let claude = URL.applicationSupportDirectory.appending(path: "Claude/claude_desktop_config.json")
        if let data = try? Data(contentsOf: claude) {
            entries += mcpServerNames(config: data).map { MCPServerEntry(name: $0, origin: .claudeDesktop) }
        }
        if let projectFolder, let data = try? Data(contentsOf: projectFolder.appending(path: ".mcp.json")) {
            for name in mcpServerNames(config: data) where !entries.contains(where: { $0.name == name }) {
                entries.append(MCPServerEntry(name: name, origin: .project))
            }
        }
        return entries
    }
}

/// An MCP server found on this Mac, and where its config came from.
public struct MCPServerEntry: Hashable, Sendable, Identifiable {
    public enum Origin: Sendable {
        case claudeDesktop
        case project
    }

    public let name: String
    public let origin: Origin
    public var id: String { name }
}
