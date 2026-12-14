import Foundation
@testable import MCPKit
import Store
import Testing

/// A server that goes on after SIGTERM, as atlassian-mcp does, is killed by stop() all the same: one left running at
/// every task source read added up to a hundred (2026-12-14).
@Test func stopKillsAServerThatIgnoresTerminate() async throws {
    let marker = "31.\(Int.random(in: 1000...9999))"
    let connection = MCPConnection(config: MCPServerConfig(name: "stubborn", transport: .stdio(
        command: "/bin/sh", args: ["-c", "trap '' TERM; exec sleep \(marker)"], env: [:]
    )))
    // Not an MCP server: connecting times out, and stops it.
    await #expect(throws: (any Error).self) { try await connection.connect(timeout: .seconds(1)) }
    try await Task.sleep(for: .seconds(2))
    let found = Process()
    found.executableURL = URL(filePath: "/usr/bin/pgrep")
    found.arguments = ["-f", "sleep \(marker)"]
    found.standardOutput = Pipe()
    try found.run()
    found.waitUntilExit()
    #expect(found.terminationStatus == 1, "the server still runs")
}
