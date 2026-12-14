import Foundation
import MCP
import Testing
@testable import StudioServers

@Suite struct LenientStdioTests {
    /// Codex sends objects under `experimental`; the Swift SDK reads strings only there and refused the handshake.
    @Test func codexInitializeBecomesReadable() throws {
        let line = Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{"codex/sandbox":{"on":true}},"extensions":{"x":{}},"elicitation":{"form":{}}},"clientInfo":{"name":"codex-mcp-client","version":"0.174.0"}}}"#.utf8)
        let cleaned = LenientStdio.cleaned(line)
        let message = try JSONSerialization.jsonObject(with: cleaned) as? [String: Any]
        let capabilities = (message?["params"] as? [String: Any])?["capabilities"] as? [String: Any]
        #expect(capabilities?["experimental"] == nil)
        #expect(capabilities?["extensions"] == nil)
        #expect(capabilities?["elicitation"] != nil)
        let params = try JSONSerialization.data(withJSONObject: message?["params"] ?? [:])
        _ = try JSONDecoder().decode(Initialize.Parameters.self, from: params)
    }

    @Test func otherMessagesPassAsTheyCame() {
        let line = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        #expect(LenientStdio.cleaned(line) == line)
    }
}
