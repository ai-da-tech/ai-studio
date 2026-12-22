@testable import AgentClients
import BuiltinTools
import Foundation
import Testing

struct AgentConfigurationTests {
    @Test func userSettingsStayOutsideStudio() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "agent's home \(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let original = home.appending(path: "personal")
        try FileManager.default.createDirectory(at: original.appending(path: "sessions"), withIntermediateDirectories: true)
        for name in ["config.toml", "auth.json", "sessions/turn"] {
            try Data(name.utf8).write(to: original.appending(path: name))
        }
        let environment = ["HOME": home.path, "CODEX_HOME": original.path, "OPENCODE_CONFIG_CONTENT": "personal"]
        func run(_ command: String) async throws -> String {
            let result = try await ProcessRunner.run("/bin/sh", ["-c", "exec " + command], environment: environment, timeout: .seconds(10))
            #expect(result.status == 0)
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let probe = #"sh -c 'test ! -e "$CODEX_HOME/config.toml" && test -f "$CODEX_HOME/auth.json" && test -f "$CODEX_HOME/sessions/turn" && echo "$CODEX_HOME"'"#
        for id in ["codex", "codex-acp"] {
            let output = try await run(AgentConfiguration.launch(probe, agent: id))
            #expect(output == home.appending(path: ".ai-studio/profiles/codex").path)
        }
        #expect(try String(contentsOf: original.appending(path: "config.toml"), encoding: .utf8) == "config.toml")
        let other = #"sh -c 'test -z "$OPENCODE_CONFIG_CONTENT" && test "$XDG_CONFIG_HOME" = "$HOME/.config" && echo "$HOME"'"#
        let first = try await run(AgentConfiguration.launch(other, agent: "opencode"))
        let second = try await run(AgentConfiguration.launch(other, agent: "cursor"))
        #expect(first != second && first.hasPrefix(home.path + "/.ai-studio/profiles/"))
    }

    @Test func claudeIgnoresPersonalSettingsWithoutABridge() {
        let command = ClaudeCodeSession.command(skipPermissions: false)
        #expect(command.contains("--setting-sources ''"))
        #expect(command.contains("--strict-mcp-config"))
        let options = ClaudeReadGuard.acpMeta["claudeCode"]?["options"]
        #expect(options?["strictMcpConfig"] == .bool(true))
        #expect(options?["settingSources"] == .array([]))
        #expect(options?["extraArgs"]?["settings"] != nil)
    }
}
