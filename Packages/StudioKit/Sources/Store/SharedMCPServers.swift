import Foundation
import Secrets

/// The MCP servers every project gets, as VS Code's user `mcp.json` has them: kept in `AI Studio/mcp.json`, in its
/// shape, with secrets in the keychain and only references to them in the file.
public enum SharedMCPServers {
    public static var file: URL { URL.applicationSupportDirectory.appending(path: "AI Studio/mcp.json") }

    public static func load(from file: URL = file) -> [MCPServerConfig] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return MCPServerConfig.servers(inConfig: data)
    }

    /// Writes them, each secret moved into `vault` first; the servers as written, with their references.
    @discardableResult
    public static func save(_ servers: [MCPServerConfig], to file: URL = file, vault: any SecretVault) throws -> [MCPServerConfig] {
        let kept = try servers.map { try MCPSecrets.store($0, scope: "shared", in: vault) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MCPServerConfig.configJSON(kept).write(to: file, options: .atomic)
        return kept
    }
}
