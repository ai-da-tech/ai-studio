import Foundation

/// What a project can be set up with that already exists on this Mac: SSH hosts and configured MCP servers.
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

    /// Where each Host of `~/.ssh/config` goes — its HostName, User and Port — as far as its own block says;
    /// wildcard blocks and Include aren't followed, so this is for showing, not for connecting.
    public static func sshHostDetails(config: String) -> [String: (address: String?, user: String?, port: Int?)] {
        var details: [String: (address: String?, user: String?, port: Int?)] = [:]
        var current: [String] = []
        for line in config.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#") else { continue }
            let words = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard words.count == 2 else { continue }
            let key = words[0].lowercased()
            let value = words[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t=\""))
            switch key {
            case "host":
                current = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init).filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
                for host in current where details[host] == nil { details[host] = (nil, nil, nil) }
            case "match":
                current = []
            case "hostname":
                for host in current where details[host]?.address == nil { details[host]?.address = value }
            case "user":
                for host in current where details[host]?.user == nil { details[host]?.user = value }
            case "port":
                for host in current where details[host]?.port == nil { details[host]?.port = Int(value) }
            default:
                break
            }
        }
        return details
    }

    /// Each Host of `~/.ssh/config` and where it goes.
    public static func sshHostDetails() -> [String: (address: String?, user: String?, port: Int?)] {
        let url = URL.homeDirectory.appending(path: ".ssh/config")
        return (try? String(contentsOf: url, encoding: .utf8)).map(sshHostDetails(config:)) ?? [:]
    }

    /// Hosts in `~/.ssh/config`.
    public static func sshHosts() -> [String] {
        let url = URL.homeDirectory.appending(path: ".ssh/config")
        return (try? String(contentsOf: url, encoding: .utf8)).map(sshHosts(config:)) ?? []
    }

    /// MCP servers configured on this Mac — in the project folder's `.mcp.json` and `.vscode/mcp.json` and in
    /// VS Code's user `mcp.json` — the first config naming a server wins.
    public static func mcpServers(projectFolder: URL? = nil) -> [MCPServerEntry] {
        var sources: [(URL, MCPServerEntry.Origin)] = []
        if let projectFolder {
            sources.append((projectFolder.appending(path: ".mcp.json"), .project))
            sources.append((projectFolder.appending(path: ".vscode/mcp.json"), .project))
        }
        sources.append((URL.applicationSupportDirectory.appending(path: "Code/User/mcp.json"), .vsCode))
        var entries: [MCPServerEntry] = []
        for (url, origin) in sources {
            guard let data = try? Data(contentsOf: url) else { continue }
            for config in MCPServerConfig.servers(inConfig: data) where !entries.contains(where: { $0.config.name == config.name }) {
                entries.append(MCPServerEntry(config: config, origin: origin))
            }
        }
        return entries
    }
}

/// An MCP server found in a config on this Mac, and which config it came from.
public struct MCPServerEntry: Hashable, Sendable, Identifiable {
    public enum Origin: Sendable {
        case project
        case vsCode
    }

    public let config: MCPServerConfig
    public let origin: Origin
    public var id: String { config.name }
}
