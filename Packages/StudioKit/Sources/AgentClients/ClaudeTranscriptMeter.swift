import AgentKit
import Foundation

/// Claude Code's spend as a turn goes, read from the transcript it keeps on this Mac
/// (`~/.claude/projects/<folder>/<session>.jsonl`): its ACP adapter and `claude -p` tell a turn's tokens only when
/// the turn ends, so a run of half an hour showed nothing spent until then (the user, 2026-12-14). Each model call
/// is one assistant message there, its usage repeated on every block of it; a message is counted once, its later
/// blocks adding only what grew. Only the main conversation: the turn's total, when it comes, brings the rest.
public struct ClaudeTranscriptMeter: Sendable {
    public let path: String
    private var offset: UInt64
    private var rest = Data()
    private var counted: [String: TokenUsage] = [:]

    /// Starts at the transcript's end: what a resumed session spent before is counted already.
    public init(path: String) {
        self.path = path
        offset = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
    }

    public init(folder: String, sessionID: String, home: String = ClaudeTranscriptMeter.home) {
        self.init(path: Self.path(folder: folder, sessionID: sessionID, home: home))
    }

    /// Claude Code's own folder: `CLAUDE_CONFIG_DIR`, else `~/.claude`.
    public static var home: String {
        ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude"
    }

    /// Claude Code names a project's folder by its path, every character but ASCII letters and digits a dash.
    public static func path(folder: String, sessionID: String, home: String = ClaudeTranscriptMeter.home) -> String {
        let name = String(folder.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return "\(home)/projects/\(name)/\(sessionID).jsonl"
    }

    /// The transcript as a shell word on the host Claude Code runs on — an SSH host, a sandbox — its folder found
    /// there; nil for a session id that isn't one.
    public static func shellPath(folder: String, sessionID: String) -> String? {
        guard !sessionID.isEmpty, sessionID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        let name = String(folder.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return "\"${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/\(name)/\(sessionID).jsonl\""
    }

    /// What was spent since the last reading; nothing while the transcript isn't there.
    public mutating func read() -> TokenUsage {
        guard let handle = FileHandle(forReadingAtPath: path) else { return TokenUsage(input: 0, output: 0) }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty else {
            return TokenUsage(input: 0, output: 0)
        }
        offset += UInt64(data.count)
        var lines = rest + data
        // A line still being written waits for the next reading.
        if let last = lines.lastIndex(of: UInt8(ascii: "\n")) {
            rest = Data(lines[(last + 1)...])
            lines = Data(lines[..<last])
        } else {
            rest = lines
            return TokenUsage(input: 0, output: 0)
        }
        return count(lines.split(separator: UInt8(ascii: "\n")).map { Data($0) })
    }

    /// The transcript's lines read so far, where it is read by lines on another host.
    public private(set) var linesRead = 0

    /// Starts after `lines` lines: a transcript on another host, read with `tail -n`.
    public init(lines: Int) {
        path = ""
        offset = 0
        linesRead = lines
    }

    /// Counts the lines that `tail -n +<linesRead + 1>` printed, followed by `@@END`: a last line without its
    /// newline is still being written, and is read again next time.
    public mutating func consume(lines text: String) -> TokenUsage {
        guard let end = text.range(of: "@@END", options: .backwards) else { return TokenUsage(input: 0, output: 0) }
        var pieces = text[..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
        pieces.removeLast()
        linesRead += pieces.count
        return count(pieces.map { Data($0.utf8) })
    }

    /// The usage of the model calls in these lines, each call once, its later blocks only by what grew.
    private mutating func count(_ lines: [Data]) -> TokenUsage {
        var spent = TokenUsage(input: 0, output: 0)
        for line in lines {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["type"] as? String == "assistant",
                  let message = entry["message"] as? [String: Any], let id = message["id"] as? String,
                  let usage = message["usage"] as? [String: Any] else { continue }
            func count(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
            let cached = count("cache_read_input_tokens"), written = count("cache_creation_input_tokens")
            let now = TokenUsage(input: count("input_tokens") + cached + written, output: count("output_tokens"), cached: cached, cacheWrite: written)
            let before = counted[id] ?? TokenUsage(input: 0, output: 0)
            spent = spent + Self.growth(from: before, to: now)
            counted[id] = TokenUsage(input: max(before.input, now.input), output: max(before.output, now.output),
                                     cached: max(before.cached, now.cached), cacheWrite: max(before.cacheWrite, now.cacheWrite))
        }
        return spent
    }

    /// The conversation's size at its last model call — what the next step would read again — from the
    /// transcript's end; nil without one.
    public static func lastContext(path: String) -> Int? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return lastContext(in: data)
    }

    /// The same, from the transcript's last lines as text: `tail` on another host.
    public static func lastContext(in data: Data) -> Int? {
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  entry["type"] as? String == "assistant", let message = entry["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any] else { continue }
            return ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
        }
        return nil
    }

    /// What `now` has over `before`, field by field, never below nothing.
    public static func growth(from before: TokenUsage, to now: TokenUsage) -> TokenUsage {
        TokenUsage(input: max(0, now.input - before.input), output: max(0, now.output - before.output),
                   cached: max(0, now.cached - before.cached), cacheWrite: max(0, now.cacheWrite - before.cacheWrite))
    }
}
