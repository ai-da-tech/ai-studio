import AgentKit
import Environments
import Foundation

/// A model reached through a subscription the user already has — Claude (Pro, Max) through Claude Code, ChatGPT
/// (Plus, Pro) through Codex — by running the vendor's own command line, signed in as the user signed it in.
/// AI Studio never sees or keeps the login. Like the on-device model it answers in text only: the program would
/// run its own tools past AI Studio's permission gate, so they are turned off (Claude) or kept to reading an empty
/// folder (Codex). An agent that should act on a project with a subscription is Claude Code or Codex as an agent.
public struct SubscriptionBackend: ModelBackend {
    public enum Program: String, Sendable, CaseIterable {
        case claude, codex

        /// The product, for messages; not translated.
        public var name: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            }
        }

        /// How the user signs the program in.
        var signIn: String {
            switch self {
            case .claude: "claude, then /login"
            case .codex: "codex login"
            }
        }
    }

    /// The model the program picks itself.
    public static let defaultModel = "default"

    public let program: Program
    private let host: any ProjectHost

    public init(_ program: Program, host: any ProjectHost = LocalHost()) {
        self.program = program
        self.host = host
    }

    /// The command line: in a new empty folder on the host, so there is nothing of the user's for the program to
    /// look at, with `prompt` on its input. `script` is what the shell runs.
    static func command(_ program: Program, model: String, system: String, prompt: String) -> String {
        // One program, as hosts start a command with `exec`.
        "sh -c " + quote(script(program, model: model, system: system, prompt: prompt))
    }

    static func script(_ program: Program, model: String, system: String, prompt: String) -> String {
        let model = model.trimmingCharacters(in: .whitespaces)
        let chosen = model.isEmpty || model == defaultModel ? nil : model
        var words: [String]
        switch program {
        case .claude:
            words = ["claude", "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                     "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence", "--disable-slash-commands"]
            if let chosen { words += ["--model", chosen] }
            if !system.isEmpty { words += ["--system-prompt", system] }
        case .codex:
            words = ["codex", "exec", "--json", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "--color", "never"]
            if let chosen { words += ["-m", chosen] }
            words.append("-")
        }
        return #"folder="$(mktemp -d)" && cd "$folder" && printf '%s' "# + quote(prompt) + " | " + words.map(quote).joined(separator: " ")
            + #"; status=$?; cd / && rm -rf "$folder"; exit $status"#
    }

    /// The conversation as one prompt: each turn is a new run, so the earlier turns go in as text. Codex has no
    /// system prompt of its own to set, so the instructions lead its prompt. The oldest turns go first when the
    /// whole would not fit on a command line (`limit` bytes).
    static func prompt(_ program: Program, system: String, messages: [ModelMessage], limit: Int = 400_000) -> String {
        var sections: [String] = []
        if program == .codex, !system.isEmpty { sections.append("Instructions:\n" + system) }
        var earlier = messages.dropLast().compactMap { message -> String? in
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, message.role != .tool else { return nil }
            return (message.role == .user ? "User: " : "You: ") + text
        }
        var size = earlier.reduce(0) { $0 + $1.utf8.count } + (messages.last?.text.utf8.count ?? 0) + (program == .codex ? system.utf8.count : 0)
        while size > limit, !earlier.isEmpty { size -= earlier.removeFirst().utf8.count }
        let last = messages.last?.text ?? ""
        if earlier.isEmpty, sections.isEmpty { return last }
        if !earlier.isEmpty { sections.append("The conversation so far:\n" + earlier.joined(separator: "\n\n")) }
        sections.append((earlier.isEmpty ? "" : "Now answer this:\n") + last)
        return sections.joined(separator: "\n\n")
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        let program = program
        let host = host
        return AsyncThrowingStream { continuation in
            let channel = Locked<ProcessChannel?>(nil)
            let task = Task {
                do {
                    let prompt = Self.prompt(program, system: request.system, messages: request.messages)
                    let command = Self.command(program, model: request.model, system: request.system, prompt: prompt)
                    let process = try ProcessChannel(host.launch(command, in: "/tmp"))
                    channel.set(process)
                    let errors = Task {
                        var text = ""
                        for await chunk in process.diagnostics where text.count < 4_000 { text += chunk }
                        return text
                    }
                    var reader = SubscriptionReader(program: program)
                    var buffer = Data()
                    read: for await chunk in process.incoming {
                        buffer.append(chunk)
                        while let newline = buffer.firstIndex(of: 0x0A) {
                            let line = Data(buffer[buffer.startIndex..<newline])
                            buffer = Data(buffer[buffer.index(after: newline)...])
                            guard line.first == UInt8(ascii: "{"), let event = try? JSONValue(json: line) else { continue }
                            for output in reader.handle(event) {
                                switch output {
                                case .text(let text): continuation.yield(.text(text))
                                case .finished: break read
                                }
                            }
                        }
                    }
                    process.close()
                    if let failure = reader.failure { throw SubscriptionError(failure) }
                    if reader.finished {
                        continuation.yield(.finished(ModelTurn(parts: [.text(reader.answer)], stopReason: .endTurn, usage: reader.usage)))
                        continuation.finish()
                        return
                    }
                    try Task.checkCancellation()
                    throw SubscriptionError(Self.unanswered(program, errors: await errors.value))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                channel.value?.close()
            }
        }
    }

    /// Why the program said nothing: most often it isn't installed here.
    static func unanswered(_ program: Program, errors: String) -> String {
        let errors = errors.trimmingCharacters(in: .whitespacesAndNewlines)
        if errors.contains("command not found") || errors.contains("not found: \(program.rawValue)") {
            return "\(program.name) isn’t installed on this Mac. Install it, sign in with “\(program.signIn)”, and try again."
        }
        let last = errors.split(separator: "\n").suffix(3).joined(separator: "\n")
        return last.isEmpty ? "\(program.name) ended without an answer." : "\(program.name) ended without an answer: \(last)"
    }
}

/// Reads a run's JSON lines: the answer as it streams, the whole answer, the tokens, and a failure.
struct SubscriptionReader {
    enum Output: Equatable {
        case text(String)
        case finished
    }

    let program: SubscriptionBackend.Program
    private(set) var answer = ""
    private(set) var usage: TokenUsage?
    private(set) var failure: String?
    private(set) var finished = false
    /// Claude's text came in pieces already, so its whole messages add nothing new.
    private var streamed = false
    private var warning: String?

    init(program: SubscriptionBackend.Program) {
        self.program = program
    }

    mutating func handle(_ event: JSONValue) -> [Output] {
        switch program {
        case .claude: claude(event)
        case .codex: codex(event)
        }
    }

    private mutating func claude(_ event: JSONValue) -> [Output] {
        switch event["type"]?.stringValue {
        case "stream_event":
            guard event["event"]?["type"]?.stringValue == "content_block_delta",
                  event["event"]?["delta"]?["type"]?.stringValue == "text_delta",
                  let text = event["event"]?["delta"]?["text"]?.stringValue, !text.isEmpty else { return [] }
            streamed = true
            answer += text
            return [.text(text)]
        case "assistant":
            guard !streamed else { return [] }
            let text = (event["message"]?["content"]?.arrayValue ?? [])
                .filter { $0["type"]?.stringValue == "text" }
                .compactMap { $0["text"]?.stringValue }
                .joined()
            guard !text.isEmpty else { return [] }
            answer += text
            return [.text(text)]
        case "result":
            finished = true
            if event["is_error"] == .bool(true) || (event["subtype"]?.stringValue).map({ $0 != "success" }) == true {
                // Such as "Not logged in · Please run /login".
                let said = event["result"]?.stringValue ?? event["error"]?.stringValue ?? answer
                failure = said.isEmpty ? "Claude Code failed." : said
            } else if let result = event["result"]?.stringValue, answer.isEmpty {
                answer = result
            }
            if let used = event["usage"] {
                let input = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { used[$0]?.numberValue }.reduce(0, +)
                usage = TokenUsage(input: Int(input), output: Int(used["output_tokens"]?.numberValue ?? 0))
            }
            return [.finished]
        default:
            return []
        }
    }

    private mutating func codex(_ event: JSONValue) -> [Output] {
        switch event["type"]?.stringValue {
        case "item.completed":
            let item = event["item"] ?? .null
            switch item["type"]?.stringValue {
            case "agent_message":
                guard let text = item["text"]?.stringValue, !text.isEmpty else { return [] }
                let piece = answer.isEmpty ? text : "\n\n" + text
                answer += piece
                return [.text(piece)]
            case "error":
                warning = item["message"]?.stringValue
                return []
            default:
                return []
            }
        case "turn.completed":
            finished = true
            if let used = event["usage"] {
                usage = TokenUsage(input: Int(used["input_tokens"]?.numberValue ?? 0), output: Int(used["output_tokens"]?.numberValue ?? 0))
            }
            return [.finished]
        case "turn.failed":
            finished = true
            failure = event["error"]?["message"]?.stringValue ?? warning ?? "Codex failed."
            return [.finished]
        case "error":
            // Retries say so here; the last word comes with turn.failed.
            warning = event["message"]?.stringValue
            return []
        default:
            return []
        }
    }
}

public struct SubscriptionError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A value shared between the stream's task and its cancellation.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

private func quote(_ word: String) -> String {
    "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
