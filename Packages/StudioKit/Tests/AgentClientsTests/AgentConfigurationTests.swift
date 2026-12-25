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

    @Test func otherAgentsFindTheSavedLoginAndGitSettings() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "agent's home \(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let files = ["opencode": ".local/share/opencode/auth.json", "cursor": ".config/cursor/auth.json", "git": ".gitconfig", "ssh": ".ssh/config"]
        for path in files.values {
            let url = home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        // Kiro's folder is made at the first start, then login written later into the real one shows in the profile.
        let probe = #"sh -c 'cat "$HOME/.local/share/opencode/auth.json" "$HOME/.config/cursor/auth.json" "$HOME/.gitconfig" "$HOME/.ssh/config"; echo; ls -d "$HOME/Library/Application Support/kiro-cli" "$HOME/.local/share/kiro-cli" 2>/dev/null; true'"#
        let result = try await ProcessRunner.run("/bin/sh", ["-c", "exec " + AgentConfiguration.launch(probe, agent: "kiro")],
                                                 environment: ["HOME": home.path], timeout: .seconds(10))
        #expect(result.status == 0)
        for path in files.values { #expect(result.output.contains(path)) }
        #expect(result.output.contains("kiro-cli"))
        let profile = home.appending(path: ".ai-studio/profiles/" + "kiro".utf8.map { String(format: "%02x", $0) }.joined())
        let linked = try FileManager.default.destinationOfSymbolicLink(atPath: profile.appending(path: ".gitconfig").path)
        #expect(linked == home.appending(path: ".gitconfig").path)
    }

    @Test func kiroFolderFromEarlierRunsIsMovedNotDeleted() async throws {
        let fm = FileManager.default
        let id = "kiro".utf8.map { String(format: "%02x", $0) }.joined()
        let kiro = "Library/Application Support/kiro-cli"
        for realHasOne in [false, true] {
            let home = fm.temporaryDirectory.appending(path: "kiro home \(UUID())")
            defer { try? fm.removeItem(at: home) }
            let profile = home.appending(path: ".ai-studio/profiles/" + id)
            try fm.createDirectory(at: profile.appending(path: kiro), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: profile.appending(path: kiro + "/data.db"))
            if realHasOne {
                try fm.createDirectory(at: home.appending(path: kiro), withIntermediateDirectories: true)
                try Data("real".utf8).write(to: home.appending(path: kiro + "/data.db"))
            }
            let result = try await ProcessRunner.run("/bin/sh", ["-c", "exec " + AgentConfiguration.launch("true", agent: "kiro")],
                                                     environment: ["HOME": home.path], timeout: .seconds(10))
            #expect(result.status == 0)
            #expect((try? fm.destinationOfSymbolicLink(atPath: profile.appending(path: kiro).path)) == home.appending(path: kiro).path)
            let real = try String(contentsOf: home.appending(path: kiro + "/data.db"), encoding: .utf8)
            #expect(real == (realHasOne ? "real" : "old"))
            let aside = try fm.contentsOfDirectory(atPath: profile.appending(path: "Library/Application Support").path).filter { $0.hasPrefix("kiro-cli.old.") }
            #expect(aside.count == (realHasOne ? 1 : 0))
        }
    }

    @Test func loginHintFollowsWhatTheAgentReports() {
        let terminal = AgentAuthMethod(id: "login", name: "Login", description: nil, type: "terminal", args: ["login", "--social"])
        let own = AgentAuthMethod(id: "key", name: "API key", description: nil, type: "agent", args: [])
        #expect(AgentAuthMethod.loginHint(program: "kiro-cli", methods: [terminal]).contains("`kiro-cli login --social`"))
        #expect(AgentAuthMethod.loginHint(program: "kiro-cli", methods: [terminal, own]).contains("API key"))
        #expect(AgentAuthMethod.loginHint(program: "kiro-cli", methods: []).contains("`kiro-cli login`"))
        #expect(ACPConnection.RemoteError(code: -32603, message: "Please log in first").needsAuthentication)
        #expect(!ACPConnection.RemoteError(code: -32603, message: "Rate limited").needsAuthentication)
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

extension AgentConfigurationTests {
    @Test func openCodeJSONReachesOnlyTheConfiguredAgent() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let text = #"{"provider":{"anthropic":{"npm":"@ai-sdk/anthropic","options":{"baseURL":"https://example.invalid/v1","apiKey":"test '$HOME"}},"openai":{"npm":"@ai-sdk/openai","options":{"apiKey":"test"}}}}"#
        let json = try OpenCodeConfiguration.validated(text)
        for id in ["opencode", "kiro", "cursor"] {
            let command = AgentConfiguration.launch(#"sh -c 'printf %s "$OPENCODE_CONFIG_CONTENT"'"#, agent: id, useOpenCodeJSON: true)
            #expect(!command.contains("apiKey"))
            let result = try await ProcessRunner.run("/bin/sh", ["-c", command], environment: ["HOME": home.path, "OPENCODE_CONFIG_CONTENT": json], timeout: .seconds(10))
            #expect(result.status == 0)
            #expect(result.output == (id == "opencode" ? text : ""))
        }
        for invalid in ["[]", "{", #"{"provider":[]}"#, text.replacingOccurrences(of: "test", with: "ab…cd")] {
            #expect(throws: OpenCodeConfiguration.Failure.self) { try OpenCodeConfiguration.validated(invalid) }
        }
    }
}

@Test func openCodeFilesArePrivateAndInvalidExportsPreserveTheOriginal() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let template = #"{"provider":{"demo":{"options":{"apiKey":"…"}}}}"#
    try Data(template.utf8).write(to: url)
    #expect(try OpenCodeConfiguration.readDraft(from: url) == template)
    let json = template.replacingOccurrences(of: "…", with: "test")
    try OpenCodeConfiguration.export(json, to: url)
    #expect(throws: OpenCodeConfiguration.Failure.self) { try OpenCodeConfiguration.export(template, to: url) }
    #expect(try OpenCodeConfiguration.readDraft(from: url) == json)
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    #expect(attrs[.posixPermissions] as? Int == 0o600)
    try Data(count: 65537).write(to: url)
    #expect(throws: OpenCodeConfiguration.Failure.self) { try OpenCodeConfiguration.readDraft(from: url) }
}
