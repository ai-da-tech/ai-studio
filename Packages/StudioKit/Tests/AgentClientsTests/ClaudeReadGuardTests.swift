import AgentKit
import Foundation
import Testing
@testable import AgentClients

/// The read guard's hook, run by `sh` as Claude Code runs it: the call's JSON on its input, a denial or nothing out.
@Suite struct ClaudeReadGuardTests {
    private func decision(_ command: String) throws -> String? {
        let input = try JSONSerialization.data(withJSONObject: [
            "session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash",
            "tool_input": ["command": command, "description": "Look"],
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", ClaudeReadGuard.script]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        guard !output.isEmpty else { return nil }
        let json = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        let specific = try #require(json["hookSpecificOutput"] as? [String: Any])
        #expect(specific["permissionDecisionReason"] as? String == ClaudeReadGuard.reason)
        return specific["permissionDecision"] as? String
    }

    @Test func plainReadsGoToRead() throws {
        for command in ["cat Package.swift", "head -n 80 Sources/App/main.swift", "sed -n '1,80p' Sources/a.swift",
                        "cat -n a.txt b.txt", "head -40 /tmp/x.log "] {
            #expect(try decision(command) == "deny", "\(command)")
        }
    }

    @Test func everythingElseGoesOn() throws {
        for command in [#"git commit -m "$(cat <<'EOF'\nFix\nEOF\n)""#, "npm test 2>&1 | tail -20", "tail -n 50 build.log",
                        "cat > out.txt", "cat src/*.swift", "grep -rn foo .", "cd App && cat a.swift", "cat \"a b.txt\"",
                        "head -n 5 a.csv | cut -d, -f1", "cat", "sed -i '' 's/a/b/' x.swift", "ls -la"] {
            #expect(try decision(command) == nil, "\(command)")
        }
    }

    @Test func theSettingsAreJSON() throws {
        let line = ClaudeCodeSession.command(skipPermissions: false, ultracode: true)
        let quoted = try #require(line.range(of: "--settings '")).upperBound
        let settings = String(line[quoted...].prefix { $0 != "'" })
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])
        #expect(parsed["ultracode"] as? Bool == true && parsed["hooks"] != nil)
        let extra = ClaudeReadGuard.acpOptions["extraArgs"]?["settings"]?.stringValue ?? ""
        #expect((try JSONSerialization.jsonObject(with: Data(extra.utf8)) as? [String: Any])?["hooks"] != nil)
    }
}
