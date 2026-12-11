import AgentKit
import BuiltinTools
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
    /// look at, with the file `input` — the prompt, written there before — on its input and removed after.
    /// `script` is what the shell runs.
    static func command(_ program: Program, model: String, system: String, input: String, effort: String? = nil, context: Int? = nil) -> String {
        // One program, as hosts start a command with `exec`.
        "sh -c " + quote(script(program, model: model, system: system, input: input, effort: effort, context: context))
    }

    /// Claude's 1M context window, asked for with a suffix on the model.
    public static let millionTokens = 1_000_000

    static func script(_ program: Program, model: String, system: String, input: String, effort: String? = nil, context: Int? = nil) -> String {
        let model = model.trimmingCharacters(in: .whitespaces)
        let chosen = model.isEmpty || model == defaultModel ? nil : model
        let effort = effort.flatMap { $0.isEmpty ? nil : $0 }
        var words: [String]
        switch program {
        case .claude:
            words = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                     "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence", "--disable-slash-commands"]
            if var chosen {
                if let context, context >= millionTokens, !chosen.hasSuffix("[1m]") { chosen += "[1m]" }
                words += ["--model", chosen]
            }
            if let effort { words += ["--effort", effort] }
            if !system.isEmpty { words += ["--system-prompt", system] }
        case .codex:
            words = ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "--color", "never"]
            if let chosen { words += ["-m", chosen] }
            if let effort { words += ["-c", "model_reasoning_effort=\"\(effort)\""] }
            if let context { words += ["-c", "model_context_window=\(context)"] }
            words.append("-")
        }
        return locate(program) + #" && folder="$(mktemp -d)" && cd "$folder" && "$program" "# + words.map(quote).joined(separator: " ")
            + " < " + quote(input) + #"; status=$?; rm -f "# + quote(input) + #"; cd / && rm -rf "$folder"; exit $status"#
    }

    /// Where the program is, as `$program`: on the PATH, or else the newest copy inside an editor's extension —
    /// Claude Code's and Codex's extensions for VS Code and Cursor carry the whole command line.
    static func locate(_ program: Program) -> String {
        let copies = switch program {
        case .claude:
            [#""$HOME"/.local/bin/claude"#, #""$HOME"/.claude/local/claude"#]
                + extensionFolders.map { #""$HOME"/\#($0)/anthropic.claude-code-*/resources/native-binary/claude"# }
        case .codex:
            extensionFolders.map { #""$HOME"/\#($0)/openai.chatgpt-*/bin/macos-*/codex"# }
        }
        let name = program.rawValue
        return #"program="$(command -v \#(name) 2>/dev/null || ls -d \#(copies.joined(separator: " ")) 2>/dev/null | sort -V | tail -n 1)"; "#
            + #"[ -n "$program" ] || { echo "\#(name): command not found" >&2; exit 127; }"#
    }

    /// `command`, which starts with the program's name, run with the program `locate` finds: on the PATH, in
    /// `~/.local/bin` where Anthropic's installer puts Claude Code, or in an editor's extension. A host starts it
    /// with `exec`, so it is one `sh -c`.
    public static func found(_ program: Program, running command: String) -> String {
        let arguments = command.hasPrefix(program.rawValue) ? String(command.dropFirst(program.rawValue.count)) : " " + command
        return "/bin/sh -c " + quote(locate(program) + #"; exec "$program""# + arguments)
    }

    /// A shell line that prints `yes` where the program is found as `found` finds it, on any host.
    public static func presence(_ program: Program) -> String {
        "/bin/sh -c " + quote(locate(program) + #" && echo yes"#) + " 2>/dev/null || echo no"
    }

    /// Where Anthropic's installer is: it puts Claude Code's own binary in `~/.local/bin`, no Node needed.
    public static let claudeInstaller = URL(string: "https://claude.ai/install.sh")!

    /// Installs the program on this Mac with its vendor's installer; Claude Code only — Codex has no such one.
    public static func install(_ program: Program) async throws {
        guard program == .claude else { throw HostFailure("\(program.name) has no installer AI Studio runs.") }
        let done = try await LocalHost().run("curl -fsSL \(claudeInstaller.absoluteString) | bash", in: NSHomeDirectory(), timeout: .seconds(900))
        guard done.status == 0 else {
            throw HostFailure(done.timedOut ? "Claude Code’s installer took too long." : String(done.output.suffix(600)))
        }
    }

    /// Whether the program is on this Mac — on the PATH or in an editor's extension — as a run would find it.
    public static func isInstalled(_ program: Program) async -> Bool {
        let found = try? await LocalHost().run(locate(program) + #" && echo "found""#, in: NSHomeDirectory(), timeout: .seconds(15))
        return found?.status == 0 && found?.output.contains("found") == true
    }

    static let extensionFolders = [".vscode/extensions", ".vscode-insiders/extensions", ".cursor/extensions", ".windsurf/extensions"]

    /// The conversation as one prompt: each turn is a new run, so the earlier turns go in as text. Codex has no
    /// system prompt of its own to set, so the instructions lead its prompt. The oldest turns go first past
    /// `limit` bytes — more than a 1M window takes; the agent sums the conversation up long before.
    static func prompt(_ program: Program, system: String, messages: [ModelMessage], limit: Int = 4_000_000) -> String {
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
                    let input = "/tmp/ai-studio-prompt-\(UUID().uuidString)"
                    try await host.write(Data(prompt.utf8), to: input)
                    let command = Self.command(program, model: request.model, system: request.system, input: input,
                                               effort: request.effort, context: request.context)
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
                usage = TokenUsage(input: Int(input), output: Int(used["output_tokens"]?.numberValue ?? 0),
                                   cached: Int(used["cache_read_input_tokens"]?.numberValue ?? 0))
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

extension SubscriptionBackend {
    /// Claude's current models by version, as Claude Code's `--model` takes them.
    public static let claudeVersions: [(id: String, name: String)] = [
        ("claude-fable-5-2", "Fable 5.2"), ("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"), ("claude-haiku-5-5", "Haiku 5.5"),
    ]

    /// Claude Code's names that follow each family's newest model, then the models by version; with `[1m]` added
    /// each gets the 1M window.
    public static let claudeModels: [ModelChoice] = ["fable", "opus", "sonnet", "haiku"].map {
        ModelChoice(id: $0, name: String(localized: "\($0.prefix(1).uppercased() + $0.dropFirst()) · newest"),
                    efforts: ["low", "medium", "high", "xhigh", "max"])
    } + claudeVersions.map { ModelChoice(id: $0.id, name: $0.name, efforts: ["low", "medium", "high", "xhigh", "max"]) }

    /// The models the program offers this user: Claude Code's names, or what Codex lists for the account it is
    /// signed in with (`codex debug models`), leaving out those it hides. Nil when Codex isn't on this Mac.
    public static func models(_ program: Program) async -> [ModelChoice]? {
        switch program {
        case .claude:
            return claudeModels
        case .codex:
            // The list carries each model's instructions too: most of a megabyte.
            guard let output = try? await ProcessRunner.run("/bin/sh", ["-c", locate(.codex) + #" && "$program" debug models 2>/dev/null"#],
                                                            environment: ["PATH": ProcessRunner.toolPath], timeout: .seconds(30), limit: 16_000_000),
                  output.status == 0, let start = output.output.firstIndex(of: "{"),
                  let list = try? JSONValue(json: Data(output.output[start...].utf8)) else { return nil }
            return codexModels(list)
        }
    }

    static func codexModels(_ list: JSONValue) -> [ModelChoice] {
        (list["models"]?.arrayValue ?? []).compactMap { model in
            guard let slug = model["slug"]?.stringValue, model["visibility"]?.stringValue != "hide" else { return nil }
            let window = model["context_window"]?.numberValue.map { Int($0) }
            let most = model["max_context_window"]?.numberValue.map { Int($0) }
            return ModelChoice(id: slug, name: model["display_name"]?.stringValue, context: window,
                               maxContext: most.flatMap { most in most > (window ?? 0) ? most : nil },
                               efforts: (model["supported_reasoning_levels"]?.arrayValue ?? []).compactMap { $0["effort"]?.stringValue },
                               defaultEffort: model["default_reasoning_level"]?.stringValue)
        }
    }
}
