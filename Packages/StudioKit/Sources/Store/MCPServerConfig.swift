import Foundation

/// An MCP server a project's agents may use, configured as VS Code does:
/// a local program over stdio, or a remote server over HTTP or SSE.
public struct MCPServerConfig: Hashable, Sendable, Codable, Identifiable {
    public var name: String
    public var transport: MCPTransport
    /// The agents that get its tools, by handle; every agent when nil. Each tool's description goes with every
    /// step of an agent's work, so one that never uses a server shouldn't carry it (the user, 2026-12-14: tokens).
    public var agents: [String]?

    public var id: String { name }

    /// Apple's Xcode bridge (`xcrun mcpbridge`, Xcode 26.3+).
    public var isXcodeBridge: Bool {
        guard case .stdio(let command, let args, _) = transport else { return false }
        return command.hasSuffix("mcpbridge") || (command.hasSuffix("xcrun") && args.first == "mcpbridge")
    }

    /// Whether `agent` gets its tools.
    public func serves(_ agent: String) -> Bool {
        agents.map { $0.contains(agent) } ?? true
    }

    public init(name: String, transport: MCPTransport) {
        self.name = name
        self.transport = transport
    }

    /// Whether it has what it needs to start: a command, or a URL.
    public var isComplete: Bool {
        switch transport {
        case .stdio(let command, _, _): !command.trimmingCharacters(in: .whitespaces).isEmpty
        case .http(let url, _), .sse(let url, _): URL(string: url)?.scheme != nil
        }
    }
}

public enum MCPTransport: Hashable, Sendable, Codable {
    /// A program AI Studio starts, talking over its standard input and output.
    case stdio(command: String, args: [String], env: [String: String])
    /// A remote server over streamable HTTP.
    case http(url: String, headers: [String: String])
    /// A remote server over server-sent events, the older remote transport.
    case sse(url: String, headers: [String: String])

    public enum Kind: String, CaseIterable, Sendable {
        case stdio, http, sse
    }

    public var kind: Kind {
        switch self {
        case .stdio: .stdio
        case .http: .http
        case .sse: .sse
        }
    }

    /// The command line or the URL, in one line.
    public var summary: String {
        switch self {
        case .stdio(let command, let args, _): ([command] + args).map(ShellWords.quote).joined(separator: " ")
        case .http(let url, _), .sse(let url, _): url
        }
    }
}

extension MCPServerConfig {
    /// Servers in a config file of either shape: VS Code's `servers` (`mcp.json`, `.vscode/mcp.json`)
    /// or `.mcp.json`'s `mcpServers`. Entries that are neither stdio nor a URL are skipped.
    public static func servers(inConfig data: Data) -> [MCPServerConfig] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let entries = (root["servers"] as? [String: Any]) ?? (root["mcpServers"] as? [String: Any]) ?? [:]
        return entries.keys.sorted().compactMap { name in
            guard let entry = entries[name] as? [String: Any] else { return nil }
            let type = (entry["type"] as? String)?.lowercased()
            if let command = entry["command"] as? String, type == nil || type == "stdio" {
                return MCPServerConfig(name: name, transport: .stdio(
                    command: command,
                    args: (entry["args"] as? [Any])?.map { "\($0)" } ?? [],
                    env: strings(entry["env"])
                ))
            }
            if let url = entry["url"] as? String {
                let headers = strings(entry["headers"])
                return MCPServerConfig(name: name, transport: type == "sse" ? .sse(url: url, headers: headers) : .http(url: url, headers: headers))
            }
            return nil
        }
    }

    /// Claude Code's servers in `~/.claude.json`: those it keeps for `folders` (its project scope, under `projects`),
    /// then its own for every project (`mcpServers` at the top).
    public static func servers(inClaudeConfig data: Data, folders: [String]) -> [MCPServerConfig] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let projects = root["projects"] as? [String: Any] ?? [:]
        var configs: [[String: Any]] = folders.compactMap { folder in
            let path = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
            return (projects[path] ?? projects[path + "/"]) as? [String: Any]
        }
        configs.append(root)
        return configs.flatMap { config -> [MCPServerConfig] in
            guard let servers = config["mcpServers"] as? [String: Any], !servers.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": servers]) else { return [] }
            return Self.servers(inConfig: data)
        }
    }

    /// Servers in a piece of JSON pasted from somewhere — a whole config (`servers` or `mcpServers`), VS Code's
    /// `"mcp": {"servers": …}` from its settings, the entries alone (`"github": {…}`), or one entry without its name,
    /// named `name` then.
    public static func servers(inSnippet text: String, name: String = "") -> [MCPServerConfig] {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // `"github": {…}` copied out of a file, without the braces around it.
        if trimmed.hasPrefix("\"") { trimmed = "{" + trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ",")) + "}" }
        guard let data = trimmed.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        func parse(_ entries: [String: Any]) -> [MCPServerConfig] {
            guard let data = try? JSONSerialization.data(withJSONObject: ["servers": entries]) else { return [] }
            return servers(inConfig: data)
        }
        if let mcp = root["mcp"] as? [String: Any] { return servers(inSnippet: String(decoding: (try? JSONSerialization.data(withJSONObject: mcp)) ?? Data(), as: UTF8.self), name: name) }
        if root["servers"] is [String: Any] || root["mcpServers"] is [String: Any] { return servers(inConfig: data) }
        if root["command"] != nil || root["url"] != nil { return parse([name.isEmpty ? "server" : name: root]) }
        return parse(root)
    }

    /// The servers as VS Code's `mcp.json` keeps them, under `servers`.
    public static func configJSON(_ servers: [MCPServerConfig]) -> Data {
        var entries: [String: Any] = [:]
        for server in servers {
            switch server.transport {
            case .stdio(let command, let args, let env):
                var entry: [String: Any] = ["type": "stdio", "command": command, "args": args]
                if !env.isEmpty { entry["env"] = env }
                entries[server.name] = entry
            case .http(let url, let headers), .sse(let url, let headers):
                var entry: [String: Any] = ["type": server.transport.kind == .sse ? "sse" : "http", "url": url]
                if !headers.isEmpty { entry["headers"] = headers }
                entries[server.name] = entry
            }
        }
        return (try? JSONSerialization.data(withJSONObject: ["servers": entries], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// The project's servers, then those for every project that the project doesn't have under the same name.
    public static func merged(_ own: [MCPServerConfig], shared: [MCPServerConfig]) -> [MCPServerConfig] {
        let names = Set(own.map(\.name))
        return own + shared.filter { !names.contains($0.name) }
    }

    private static func strings(_ value: Any?) -> [String: String] {
        guard let object = value as? [String: Any] else { return [:] }
        return object.mapValues { "\($0)" }
    }
}

/// Splits and joins command lines as a shell would for plain words, single and double quotes and backslashes.
public enum ShellWords {
    public static func split(_ line: String) -> [String] {
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for character in line {
            if escaped {
                word.append(character)
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
                inWord = true
            } else if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                inWord = true
            } else if character.isWhitespace {
                if inWord { words.append(word) }
                word = ""
                inWord = false
            } else {
                word.append(character)
                inWord = true
            }
        }
        if inWord { words.append(word) }
        return words
    }

    /// The word as it should be typed: unchanged when plain, otherwise in single quotes.
    public static func quote(_ word: String) -> String {
        let plain = !word.isEmpty && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./:@=+,%".contains($0) }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func join(_ words: [String]) -> String {
        words.map(quote).joined(separator: " ")
    }
}

/// `KEY=value` lines for environment variables and `Name: value` lines for headers, as the editor shows them.
public enum KeyValueLines {
    public static func parse(_ text: String, separator: Character) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let index = line.firstIndex(of: separator) else { continue }
            let key = line[..<index].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            result[key] = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    public static func format(_ values: [String: String], separator: String) -> String {
        values.keys.sorted().map { "\($0)\(separator)\(values[$0] ?? "")" }.joined(separator: "\n")
    }
}
