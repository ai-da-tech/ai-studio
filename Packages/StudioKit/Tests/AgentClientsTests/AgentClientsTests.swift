@testable import AgentClients
import AgentKit
import Environments
import Foundation
import Testing

@Suite struct ExternalAgentSessionTests {
    static let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "fake_acp_agent.py").path(percentEncoded: false)

    func session(in folder: String, allow: Bool) throws -> ExternalAgentSession {
        let host = LocalHost()
        return try ExternalAgentSession(
            name: "Fake", launch: host.launch("python3 -u '\(Self.script)'", in: folder), host: host, folder: folder
        ) { request in
            #expect(request.title == "Run echo")
            #expect(request.detail.contains("echo hi"))
            return allow ? request.options.first { $0.kind == "allow_once" }?.id : nil
        }
    }

    func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "acp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "one\ntwo\nthree\n".write(to: url.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        return url.path(percentEncoded: false)
    }

    @Test func aTurnUsesFilesPermissionAndATerminal() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let agent = try session(in: folder, allow: true)
        try await agent.connect()
        #expect(await agent.agentInfo == "Fake Agent 1.0")
        #expect(await agent.authMethods.map(\.id) == ["api-key"])
        try await agent.authenticate("api-key")
        try await agent.startSession()
        var message = ""
        var updates: [AgentUpdate] = []
        for await update in try await agent.prompt("hello") {
            updates.append(update)
            if case .message(let text) = update { message += text }
        }
        #expect(message == "line2=two; permission=yes; ran=from terminal / 0")
        #expect(updates.contains(.thought("thinking")))
        #expect(updates.contains(.plan(["[in_progress] read"])))
        #expect(updates.contains(.tool(id: "t1", title: "Read notes.txt", kind: "read", status: "in_progress")))
        #expect(updates.last == .finished("end_turn"))
        #expect(try String(contentsOfFile: folder + "/answer.txt", encoding: .utf8) == "answered: hello")
        await agent.close()
    }

    @Test func refusingPicksTheAgentsRejectOption() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let agent = try session(in: folder, allow: false)
        try await agent.connect()
        try await agent.startSession()
        var message = ""
        for await update in try await agent.prompt("hi") {
            if case .message(let text) = update { message += text }
        }
        #expect(message == "line2=two; permission=no; ran=")
        await agent.close()
    }
}

@Suite struct AgentCatalogTests {
    let registry = """
    {"version": "1.0.0", "agents": [
      {"id": "claude-acp", "name": "Claude Agent", "version": "0.110.0", "description": "Claude",
       "distribution": {"npx": {"package": "@agentclientprotocol/claude-agent-acp@0.110.0"}}},
      {"id": "gemini", "name": "Gemini CLI", "version": "0.71.1", "description": "Gemini",
       "distribution": {"npx": {"package": "@google/gemini-cli@0.71.1", "args": ["--acp"]}}},
      {"id": "goose", "name": "goose", "version": "1.60.2", "description": "goose",
       "distribution": {"binary": {"linux-x86_64": {"archive": "https://example.com/goose.tar.bz2", "cmd": "./goose", "args": ["acp"], "sha256": "abc"}}}},
      {"id": "broken", "name": "No way to run it", "distribution": {}}
    ], "extensions": []}
    """

    @Test func parsesTheRegistry() throws {
        let agents = try AgentCatalog.parse(Data(registry.utf8))
        #expect(agents.map(\.id) == ["claude-acp", "gemini", "goose"])
        #expect(agents[1].command(platform: "darwin-aarch64") == "npx -y @google/gemini-cli@0.71.1 --acp")
        #expect(agents[2].command(platform: "linux-x86_64") == "\"$HOME/.ai-studio/agents/goose/1.60.2/goose\" acp")
        #expect(agents[2].command(platform: "darwin-aarch64") == nil)
        let install = try #require(agents[2].installScript(platform: "linux-x86_64"))
        #expect(install.contains("curl -fsSL -o download 'https://example.com/goose.tar.bz2'"))
        #expect(install.contains("abc  download"))
        #expect(install.contains("tar -xjf download"))
        #expect(agents[0].apiKeyVariable == "ANTHROPIC_API_KEY")
        #expect(agents[0].installScript(platform: "linux-x86_64")?.contains("npm cache add @agentclientprotocol/claude-agent-acp@0.110.0") == true)
    }

    @Test func platforms() {
        #expect(AgentCatalog.platform(uname: "Darwin arm64") == "darwin-aarch64")
        #expect(AgentCatalog.platform(uname: "Linux x86_64\n") == "linux-x86_64")
        #expect(AgentCatalog.platform(uname: "Linux aarch64") == "linux-aarch64")
        #expect(AgentCatalog.platform(uname: "FreeBSD amd64") == nil)
    }
}
