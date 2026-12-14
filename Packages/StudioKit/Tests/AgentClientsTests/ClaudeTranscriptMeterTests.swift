import AgentKit
import Foundation
import Testing
@testable import AgentClients

@Suite struct ClaudeTranscriptMeterTests {
    private func line(_ id: String, input: Int, cached: Int, written: Int, output: Int) -> String {
        #"{"type":"assistant","message":{"id":"\#(id)","usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cached),"cache_creation_input_tokens":\#(written),"output_tokens":\#(output)}}}"# + "\n"
    }

    /// What the session spent before is skipped; a call's blocks count once, its later ones only by what grew;
    /// a line half written waits for the next reading.
    @Test func countsEachCallOnceAsTheTranscriptGrows() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "meter-\(UUID().uuidString).jsonl").path(percentEncoded: false)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try line("old", input: 5, cached: 1000, written: 0, output: 50).write(toFile: path, atomically: true, encoding: .utf8)
        var meter = ClaudeTranscriptMeter(path: path)
        let handle = try #require(FileHandle(forWritingAtPath: path))
        handle.seekToEndOfFile()
        let first = line("a", input: 2, cached: 900, written: 100, output: 10) + #"{"type":"user","message":{}}"# + "\n" + line("a", input: 2, cached: 900, written: 100, output: 40)
        handle.write(Data(first.utf8))
        let half = line("b", input: 1, cached: 1000, written: 20, output: 5)
        handle.write(Data(half.prefix(30).utf8))
        #expect(meter.read() == TokenUsage(input: 1002, output: 40, cached: 900, cacheWrite: 100))
        handle.write(Data(half.dropFirst(30).utf8))
        #expect(meter.read() == TokenUsage(input: 1021, output: 5, cached: 1000, cacheWrite: 20))
        #expect(meter.read() == TokenUsage(input: 0, output: 0))
        try handle.close()
    }

    /// The conversation's size is its last call's input, the cache's reads and writes with it.
    @Test func theLastCallTellsTheConversationsSize() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "size-\(UUID().uuidString).jsonl").path(percentEncoded: false)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(ClaudeTranscriptMeter.lastContext(path: path) == nil)
        try (line("a", input: 1, cached: 50_000, written: 0, output: 9) + line("b", input: 3, cached: 120_000, written: 7_000, output: 40) + #"{"type":"user","message":{}}"# + "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        #expect(ClaudeTranscriptMeter.lastContext(path: path) == 127_003)
    }

    /// On another host the new lines come from `tail -n`, then `@@END`: a line without its newline is read again.
    @Test func readsAnotherHostsTranscriptByLines() throws {
        var meter = ClaudeTranscriptMeter(lines: 3)
        let a = line("a", input: 2, cached: 900, written: 100, output: 10), b = line("b", input: 1, cached: 1000, written: 20, output: 5)
        #expect(meter.consume(lines: a + a.replacingOccurrences(of: "10}", with: "40}") + String(b.prefix(30)) + "@@END") == TokenUsage(input: 1002, output: 40, cached: 900, cacheWrite: 100))
        #expect(meter.linesRead == 5)
        #expect(meter.consume(lines: b + "@@END") == TokenUsage(input: 1021, output: 5, cached: 1000, cacheWrite: 20))
        #expect(meter.linesRead == 6)
        #expect(meter.consume(lines: "@@END") == TokenUsage(input: 0, output: 0))
        #expect(meter.consume(lines: "ssh: connection refused") == TokenUsage(input: 0, output: 0))
        #expect(meter.linesRead == 6)
        #expect(ClaudeTranscriptMeter.lastContext(in: Data((a + b).utf8)) == 1021)
    }

    @Test func theTranscriptsPathOnAnotherHost() {
        #expect(ClaudeTranscriptMeter.shellPath(folder: "/home/me/t.project", sessionID: "61ca-08a6")
            == #""${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/-home-me-t-project/61ca-08a6.jsonl""#)
        #expect(ClaudeTranscriptMeter.shellPath(folder: "/x", sessionID: "a; rm -rf ~") == nil)
    }

    @Test func namesTheTranscriptAsClaudeCodeDoes() {
        #expect(ClaudeTranscriptMeter.path(folder: "/Users/me/Sources/t.project", sessionID: "61ca", home: "/h/.claude")
            == "/h/.claude/projects/-Users-me-Sources-t-project/61ca.jsonl")
    }
}
