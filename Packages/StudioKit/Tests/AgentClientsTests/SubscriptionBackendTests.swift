import AgentKit
@testable import AgentClients
import Environments
import Foundation
import Testing

@Suite struct SubscriptionBackendTests {
    @Test func claudeAnswersWithoutToolsInAnEmptyFolder() {
        let script = SubscriptionBackend.script(.claude, model: "sonnet", system: "Be brief.", prompt: "It's 2 o'clock")
        #expect(script.hasPrefix(#"folder="$(mktemp -d)" && cd "$folder" && printf '%s' 'It'\''s 2 o'\''clock' | 'claude' '-p'"#))
        #expect(script.contains("'--tools' ''"))
        #expect(script.contains("'--model' 'sonnet'"))
        #expect(script.contains("'--system-prompt' 'Be brief.'"))
        #expect(script.hasSuffix(#"; status=$?; cd / && rm -rf "$folder"; exit $status"#))
        #expect(!SubscriptionBackend.script(.claude, model: SubscriptionBackend.defaultModel, system: "", prompt: "x").contains("--model"))
        #expect(SubscriptionBackend.command(.claude, model: "", system: "", prompt: "x").hasPrefix("sh -c 'folder="))
    }

    @Test func codexReadsOnlyAndTakesThePromptFromItsInput() {
        let script = SubscriptionBackend.script(.codex, model: "default", system: "Be brief.", prompt: "Hi")
        #expect(script.contains("'codex' 'exec' '--json' '--skip-git-repo-check' '--ephemeral' '--sandbox' 'read-only'"))
        #expect(script.contains("'-'; status"))
        #expect(!script.contains("'-m'"))
        #expect(SubscriptionBackend.script(.codex, model: "gpt-5.5", system: "", prompt: "Hi").contains("'-m' 'gpt-5.5'"))
    }

    @Test func theConversationGoesInAsText() {
        let messages: [ModelMessage] = [.user("What is 2+2?"), ModelMessage(role: .assistant, parts: [.text("4")]), .user("And times 3?")]
        #expect(SubscriptionBackend.prompt(.claude, system: "S", messages: [.user("Hi")]) == "Hi")
        #expect(SubscriptionBackend.prompt(.claude, system: "S", messages: messages) == "The conversation so far:\nUser: What is 2+2?\n\nYou: 4\n\nNow answer this:\nAnd times 3?")
        #expect(SubscriptionBackend.prompt(.codex, system: "S", messages: [.user("Hi")]) == "Instructions:\nS\n\nHi")
        let long = SubscriptionBackend.prompt(.claude, system: "", messages: messages, limit: 20)
        #expect(!long.contains("2+2") && long.contains("You: 4") && long.hasSuffix("And times 3?"))
    }

    @Test func claudesPiecesThenItsResult() throws {
        var reader = SubscriptionReader(program: .claude)
        #expect(reader.handle(try event(#"{"type":"system","subtype":"init","model":"claude-sonnet-5-5"}"#)) == [])
        #expect(reader.handle(try event(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}}"#)) == [.text("Hel")])
        #expect(reader.handle(try event(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}}"#)) == [.text("lo")])
        #expect(reader.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Hello"}]}}"#)) == [])
        #expect(reader.handle(try event(#"{"type":"result","subtype":"success","is_error":false,"result":"Hello","usage":{"input_tokens":3,"cache_read_input_tokens":10,"output_tokens":2}}"#)) == [.finished])
        #expect(reader.answer == "Hello" && reader.failure == nil)
        #expect(reader.usage == TokenUsage(input: 13, output: 2))
    }

    @Test func claudeNotSignedInIsTheFailure() throws {
        var reader = SubscriptionReader(program: .claude)
        _ = reader.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Not logged in · Please run /login"}]}}"#))
        _ = reader.handle(try event(#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#))
        #expect(reader.failure == "Not logged in · Please run /login")
    }

    @Test func codexsMessageAndTokens() throws {
        var reader = SubscriptionReader(program: .codex)
        _ = reader.handle(try event(#"{"type":"thread.started","thread_id":"t"}"#))
        #expect(reader.handle(try event(#"{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Hi!"}}"#)) == [.text("Hi!")])
        #expect(reader.handle(try event(#"{"type":"turn.completed","usage":{"input_tokens":14240,"cached_input_tokens":0,"output_tokens":6}}"#)) == [.finished])
        #expect(reader.answer == "Hi!" && reader.usage == TokenUsage(input: 14240, output: 6))
    }

    @Test func codexsFailureSaysWhy() throws {
        var reader = SubscriptionReader(program: .codex)
        _ = reader.handle(try event(#"{"type":"error","message":"Reconnecting… 1/5"}"#))
        _ = reader.handle(try event(#"{"type":"turn.failed","error":{"message":"The 'gpt-5' model is not supported when using Codex with a ChatGPT account."}}"#))
        #expect(reader.failure == "The 'gpt-5' model is not supported when using Codex with a ChatGPT account.")
    }

    @Test func aMissingProgramIsNamed() {
        #expect(SubscriptionBackend.unanswered(.codex, errors: "zsh:1: command not found: codex\n").hasPrefix("Codex isn’t installed on this Mac."))
        #expect(SubscriptionBackend.unanswered(.claude, errors: "") == "Claude Code ended without an answer.")
    }

    /// The command as a shell runs it, with stand-ins for the programs: the prompt arrives whole on their input,
    /// in an empty folder that is gone afterwards.
    @Test func theCommandRunsInAShell() throws {
        let bin = FileManager.default.temporaryDirectory.appending(path: "subscription-bin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bin) }
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "codex")
        try """
        #!/bin/sh
        input="$(cat)"
        printf '{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"%s in %s with %s"}}\\n' "$input" "$(ls -A | wc -l | tr -d ' ')" "$*"
        printf '%s' "$PWD" > "\(bin.path(percentEncoded: false))/pwd"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))

        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", SubscriptionBackend.command(.codex, model: "default", system: "", prompt: "it's \"quoted\"")]
        process.environment = ["PATH": bin.path(percentEncoded: false) + ":/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let line = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(line.contains(#"it's "quoted" in 0 with exec --json"#), "\(line)")
        let folder = try String(contentsOf: bin.appending(path: "pwd"), encoding: .utf8)
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    /// A real subscription in a Docker Sandbox whose kit is signed in:
    /// `STUDIO_SUBSCRIPTION_SANDBOX=<sandbox>:<claude|codex>`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SUBSCRIPTION_SANDBOX"] != nil), .timeLimit(.minutes(3)))
    func aSubscriptionAnswersInASandbox() async throws {
        let spec = ProcessInfo.processInfo.environment["STUDIO_SUBSCRIPTION_SANDBOX"]!.split(separator: ":").map(String.init)
        let program = try #require(SubscriptionBackend.Program(rawValue: spec.count > 1 ? spec[1] : "codex"))
        let backend = SubscriptionBackend(program, host: SandboxHost(name: spec[0]))
        let request = ModelRequest(model: SubscriptionBackend.defaultModel, system: "Answer with one word.", messages: [.user("What colour is the sky on a clear day?")], tools: [], maxTokens: 100)
        var streamed = ""
        var turn: ModelTurn?
        for try await event in backend.stream(request) {
            switch event {
            case .text(let text): streamed += text
            case .finished(let finished): turn = finished
            }
        }
        let answer = try #require(turn).parts.first
        #expect(answer == .text(streamed))
        #expect(streamed.lowercased().contains("blue"), "\(streamed)")
        #expect((turn?.usage?.output ?? 0) > 0)
    }

    private func event(_ json: String) throws -> JSONValue {
        try JSONValue(json: Data(json.utf8))
    }
}

/// A command-line agent asked as a colleague reads the project itself without changing it:
/// `STUDIO_CLI_READER=<sandbox>:<claude|codex>:<folder with note.txt>`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_CLI_READER"] != nil))
struct LiveReaderTests {
    @Test(.timeLimit(.minutes(5)))
    func aColleagueReadsTheProjectAndChangesNothing() async throws {
        let spec = ProcessInfo.processInfo.environment["STUDIO_CLI_READER"]!.split(separator: ":", maxSplits: 2).map(String.init)
        let agent = try #require(CLIAgent(rawValue: spec[1]))
        let host = SandboxHost(name: spec[0])
        let session = try agent.session(on: host, in: spec[2], freely: false)
        var said = ""
        for await update in try await session.prompt("Read note.txt in this folder and tell me the code word in it. Don't change anything.") {
            if case .message(let text) = update { said += text }
        }
        await session.close()
        #expect(said.lowercased().contains("pelican"), "\(said)")
        let listing = try await host.run("ls -A", in: spec[2], timeout: .seconds(30))
        #expect(listing.output.split(separator: "\n").sorted() == ["note.txt"], "\(listing.output)")
    }
}
