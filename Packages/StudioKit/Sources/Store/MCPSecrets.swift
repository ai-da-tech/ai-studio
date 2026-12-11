import Foundation
import Secrets

/// Keeps MCP servers' tokens, passwords and connection strings out of the database: on save they go to the
/// keychain and the server's config keeps a reference; right before a server starts, the references are filled
/// back in, in memory only.
public enum MCPSecrets {
    static let prefix = "keychain:"

    /// Whether a variable or header by this name holds a secret: a token, password, key, credential or a
    /// connection string (which carries the password).
    public static func isSecret(name: String) -> Bool {
        let name = name.uppercased()
        return ["TOKEN", "SECRET", "PASSWORD", "PWD", "KEY", "AUTH", "CONNECTION_STRING", "CREDENTIAL"].contains { name.contains($0) }
    }

    /// Whether this variable or header holds a secret: by its name, or by its value — a URL that carries a
    /// password (`amqps://user:password@host`, `redis://:password@host`), whatever the variable is called.
    public static func isSecret(name: String, value: String) -> Bool {
        isSecret(name: name) || carriesPassword(value)
    }

    static func carriesPassword(_ value: String) -> Bool {
        guard let scheme = value.range(of: "://"), let at = value.range(of: "@", options: .backwards) else { return false }
        guard scheme.upperBound < at.lowerBound else { return false }
        let userInfo = value[scheme.upperBound..<at.lowerBound]
        guard !userInfo.contains("/"), let colon = userInfo.firstIndex(of: ":") else { return false }
        return userInfo.index(after: colon) < userInfo.endIndex
    }

    /// A reference, whole (`keychain:<account>`) or after a scheme (`Bearer keychain:<account>`).
    public static func isReference(_ value: String) -> Bool {
        value.hasPrefix(prefix) || value.hasPrefix("Bearer " + prefix)
    }

    /// The server with each secret value saved in `vault` under the project and the server, and replaced by
    /// a reference to it. Values already references stay as they are.
    public static func store(_ server: MCPServerConfig, of projectID: UUID, in vault: any SecretVault) throws -> MCPServerConfig {
        try store(server, scope: projectID.uuidString.lowercased(), in: vault)
    }

    /// As above, under `scope` — a project's id, or `shared` for the servers every project gets.
    public static func store(_ server: MCPServerConfig, scope: String, in vault: any SecretVault) throws -> MCPServerConfig {
        func keep(_ values: [String: String], kind: String) throws -> [String: String] {
            var kept = values
            for (name, value) in values where isSecret(name: name, value: value) && !isReference(value) && !value.isEmpty {
                let account = "mcp.\(scope).\(server.name).\(kind).\(name)"
                try vault.save(value, as: account)
                kept[name] = prefix + account
            }
            return kept
        }
        var server = server
        switch server.transport {
        case .stdio(let command, let args, let env):
            server.transport = .stdio(command: command, args: args, env: try keep(env, kind: "env"))
        case .http(let url, let headers):
            server.transport = .http(url: url, headers: try keep(headers, kind: "header"))
        case .sse(let url, let headers):
            server.transport = .sse(url: url, headers: try keep(headers, kind: "header"))
        }
        return server
    }

    /// The server as it starts: references replaced by the secrets they name. A missing secret fails, naming it.
    public static func resolve(_ server: MCPServerConfig, from vault: any SecretVault) throws -> MCPServerConfig {
        func fill(_ values: [String: String]) throws -> [String: String] {
            try values.mapValues { value in
                guard isReference(value), let marker = value.range(of: prefix) else { return value }
                let account = String(value[marker.upperBound...])
                guard let secret = try vault.read(account) else { throw MissingSecret(account: account) }
                return String(value[..<marker.lowerBound]) + secret
            }
        }
        var server = server
        switch server.transport {
        case .stdio(let command, let args, let env): server.transport = .stdio(command: command, args: args, env: try fill(env))
        case .http(let url, let headers): server.transport = .http(url: url, headers: try fill(headers))
        case .sse(let url, let headers): server.transport = .sse(url: url, headers: try fill(headers))
        }
        return server
    }

    /// The keychain accounts a server's references name.
    static func accounts(of server: MCPServerConfig) -> Set<String> {
        let values: [String] = switch server.transport {
        case .stdio(_, _, let env): Array(env.values)
        case .http(_, let headers), .sse(_, let headers): Array(headers.values)
        }
        // Only the project's own: a reference to a secret AI Studio keeps for itself (its GitHub token) isn't
        // the server's to delete.
        return Set(values.compactMap { value in
            guard isReference(value), let marker = value.range(of: prefix) else { return nil }
            let account = String(value[marker.upperBound...])
            return account.hasPrefix("mcp.") ? account : nil
        })
    }

    public struct MissingSecret: LocalizedError {
        public let account: String
        public var errorDescription: String? { "The keychain has no secret \(account); enter it again in Edit Project." }
    }
}
