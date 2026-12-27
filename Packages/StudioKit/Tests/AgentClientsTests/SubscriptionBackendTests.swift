import AgentKit
@testable import AgentClients
import BuiltinTools
import Environments
import Foundation
import Testing

@Suite struct SubscriptionBackendTests {
    /// Claude Code where Anthropic's installer puts it — not on the PATH, no editor — is found and started, with
    /// the agent's arguments; nowhere, the check says no.
    @Test func claudeInLocalBinIsFoundWithoutAnEditor() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "claude-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        func run(_ line: String) throws -> String {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", line]
            process.environment = ["HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(try run(CLIAgent.claude.presence) == "no\n")
        let bin = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let claude = bin.appending(path: "claude")
        try "#!/bin/sh\necho \"ran $*\"\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path(percentEncoded: false))
        #expect(try run(CLIAgent.claude.presence) == "yes\n")
        #expect(try run(CLIAgent.claude.found(running: "claude -p --verbose")) == "ran -p --verbose\n")
        // An editor's copy as well: the installer's still wins.
        let editor = home.appending(path: ".vscode/extensions/anthropic.claude-code-9.9.9/resources/native-binary")
        try FileManager.default.createDirectory(at: editor, withIntermediateDirectories: true)
        try "#!/bin/sh\necho editor\n".write(to: editor.appending(path: "claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editor.appending(path: "claude").path(percentEncoded: false))
        #expect(try run(CLIAgent.claude.found(running: "claude -p")) == "ran -p\n")
        // OpenCode where its installer puts it; the others aren't there.
        let opencode = home.appending(path: ".opencode/bin")
        try FileManager.default.createDirectory(at: opencode, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: claude, to: opencode.appending(path: "opencode"))
        #expect(try run(CLIAgent.opencode.found(running: "opencode acp")) == "ran acp\n")
        #expect(try run(CLIAgent.cursor.presence) == "no\n")
    }

    @Test func claudeAnswersWithoutToolsInAnEmptyFolder() {
        let script = SubscriptionBackend.script(model: "sonnet", system: "Be brief.")
        #expect(script.hasPrefix(#"program="$(command -v claude 2>/dev/null || { ls -d "$HOME"/.local/bin/claude 2>/dev/null | sort -V | tail -n 1; "#))
        #expect(script.contains(#" && folder="$(mktemp -d)" && trap 'cd / && rm -rf "$folder"' EXIT && trap 'exit 143' TERM HUP && cd "$folder" && "$program" '-p' '--input-format' 'stream-json'"#))
        #expect(script.contains("'--tools' ''"))
        #expect(script.contains("'--model' 'sonnet'"))
        #expect(script.hasSuffix("'--system-prompt' 'Be brief.'"))
        #expect(!SubscriptionBackend.script(model: SubscriptionBackend.defaultModel, system: "").contains("--model"))
        #expect(SubscriptionBackend.command(model: "", system: "").hasPrefix("sh -c 'program="))
    }

    @Test func effortAndContextBecomeTheProgramsOwnOptions() {
        let claude = SubscriptionBackend.script(model: "opus", system: "", effort: "xhigh", context: 1_000_000)
        #expect(claude.hasSuffix("'--model' 'opus[1m]' '--effort' 'xhigh'"))
        #expect(SubscriptionBackend.script(model: "opus", system: "", context: 200_000).hasSuffix("'--model' 'opus'"))
        // Without a model of its own there is nothing to ask the larger window for.
        #expect(!SubscriptionBackend.script(model: "default", system: "", context: 1_000_000).contains("[1m]"))
    }

    @Test func theProgramIsFoundInAnEditorsExtensionWhenNotOnThePath() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "subscription-home-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        for version in ["2.1.9", "2.1.10"] {
            let folder = home.appending(path: ".vscode/extensions/anthropic.claude-code-\(version)-darwin-arm64/resources/native-binary")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "claude")
            try "#!/bin/sh\necho \(version)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
        }
        let script = SubscriptionBackend.locate(.claude) + #" && "$program""#
        let found = try await ProcessRunner.run("/bin/sh", ["-c", script], environment: ["HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin"], timeout: .seconds(10))
        #expect(found.output.trimmingCharacters(in: .whitespacesAndNewlines) == "2.1.10")
        let none = try await ProcessRunner.run("/bin/sh", ["-c", SubscriptionBackend.locate(.codex)], environment: ["HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin"], timeout: .seconds(10))
        #expect(none.status == 127)
    }

    @Test func theConversationGoesInAsText() {
        let messages: [ModelMessage] = [.user("What is 2+2?"), ModelMessage(role: .assistant, parts: [.text("4")]), .user("And times 3?")]
        #expect(SubscriptionBackend.prompt(messages: [.user("Hi")]) == "Hi")
        #expect(SubscriptionBackend.prompt(messages: messages) == "The conversation so far:\nUser: What is 2+2?\n\nYou: 4\n\nNow answer this:\nAnd times 3?")
        let long = SubscriptionBackend.prompt(messages: messages, limit: 20)
        #expect(!long.contains("2+2") && long.contains("You: 4") && long.hasSuffix("And times 3?"))
    }

    @Test func claudesPiecesThenItsResult() throws {
        var reader = SubscriptionReader()
        #expect(reader.handle(try event(#"{"type":"system","subtype":"init","model":"claude-sonnet-5-5"}"#)) == [])
        #expect(reader.handle(try event(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}}"#)) == [.text("Hel")])
        #expect(reader.handle(try event(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}}"#)) == [.text("lo")])
        #expect(reader.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Hello"}]}}"#)) == [])
        #expect(reader.handle(try event(#"{"type":"result","subtype":"success","is_error":false,"result":"Hello","usage":{"input_tokens":3,"cache_read_input_tokens":10,"output_tokens":2}}"#)) == [.finished])
        #expect(reader.answer == "Hello" && reader.failure == nil)
        #expect(reader.usage == TokenUsage(input: 13, output: 2, cached: 10))
    }

    @Test func claudeNotSignedInIsTheFailure() throws {
        var reader = SubscriptionReader()
        _ = reader.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"text","text":"Not logged in · Please run /login"}]}}"#))
        _ = reader.handle(try event(#"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}"#))
        #expect(reader.failure == "Not logged in · Please run /login")
    }

    @Test func thinkingComesAsItStreamsOrWhole() throws {
        var streaming = SubscriptionReader()
        #expect(streaming.handle(try event(#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Hmm"}}}"#)) == [.thinking("Hmm")])
        #expect(streaming.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Hmm"},{"type":"text","text":"Hi"}]}}"#)) == [.text("Hi")])
        var whole = SubscriptionReader()
        #expect(whole.handle(try event(#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Hmm"},{"type":"text","text":"Hi"}]}}"#)) == [.thinking("Hmm"), .text("Hi")])
    }

    @Test func aMissingProgramIsNamed() {
        #expect(SubscriptionBackend.unanswered(.codex, errors: "zsh:1: command not found: codex\n").hasPrefix("Codex isn’t installed on this Mac."))
        #expect(SubscriptionBackend.unanswered(.claude, errors: "") == "Claude Code ended without an answer.")
    }

    /// The command as a shell runs it, with a stand-in for the program: it runs in an empty folder that is gone
    /// afterwards — when the program ends, and when it is stopped as a kept run is, its whole tree sent SIGTERM.
    @Test(.timeLimit(.minutes(1))) func theProgramRunsInAnEmptyFolderGoneAfter() async throws {
        let bin = FileManager.default.temporaryDirectory.appending(path: "subscription-bin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bin) }
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "codex")
        try """
        #!/bin/sh
        printf '%s' "$PWD" > "\(bin.path(percentEncoded: false))/pwd"
        [ "$1" = wait ] && exec sleep 30
        read line
        printf '%s in %s with %s\\n' "$line" "$(ls -A | wc -l | tr -d ' ')" "$*"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))

        func start(_ word: String) throws -> (Process, Pipe, Pipe) {
            try? FileManager.default.removeItem(at: bin.appending(path: "pwd"))
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", SubscriptionBackend.inEmptyFolder(.codex, [word])]
            process.environment = ["PATH": bin.path(percentEncoded: false) + ":/usr/bin:/bin"]
            let (input, output) = (Pipe(), Pipe())
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            return (process, input, output)
        }
        func folder() async throws -> String {
            for _ in 0..<100 {
                if let folder = try? String(contentsOf: bin.appending(path: "pwd"), encoding: .utf8), !folder.isEmpty { return folder }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw SubscriptionError("The program never started.")
        }

        // Foundation's blocking wait can stall a cooperative test worker even after SIGTERM.
        // Leave the worker available for process notifications and honor the test deadline.
        func waitForExit(_ process: Process) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while process.isRunning {
                guard ContinuousClock.now < deadline else {
                    ProcessTree.end(process)
                    throw SubscriptionError("Test process did not exit within ten seconds.")
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let (answering, input, output) = try start("app-server")
        try input.fileHandleForWriting.write(contentsOf: Data(#"it's "quoted""#.utf8 + [0x0A]))
        try await waitForExit(answering)
        let line = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(answering.terminationStatus == 0)
        #expect(line == #"it's "quoted" in 0 with app-server"# + "\n", "\(line)")
        #expect(!FileManager.default.fileExists(atPath: try await folder()))

        let (waiting, _, _) = try start("wait")
        let kept = try await folder()
        #expect(FileManager.default.fileExists(atPath: kept))
        ProcessTree.end(waiting)
        try await waitForExit(waiting)
        #expect(!FileManager.default.fileExists(atPath: kept))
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
            case .thinking, .toolCall: break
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

@Suite struct SubscriptionModelsTests {
    @Test func codexListsWhatItShowsWithLevelsAndWindows() throws {
        let list = try JSONValue(json: Data(#"""
        {"models":[
          {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","default_reasoning_level":"low",
           "supported_reasoning_levels":[{"effort":"low"},{"effort":"max"}],"context_window":500000,"max_context_window":872000},
          {"slug":"gpt-reserve","visibility":"hide"},
          {"slug":"gpt-6-luna","visibility":"list","context_window":272000,"max_context_window":272000}
        ]}
        """#.utf8))
        #expect(SubscriptionBackend.codexModels(list) == [
            ModelChoice(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", context: 500_000, maxContext: 872_000, efforts: ["low", "max"], defaultEffort: "low"),
            ModelChoice(id: "gpt-6-luna", context: 272_000, efforts: []),
        ])
    }
}

/// On this Mac, with Codex installed (on the PATH or in an editor's extension): `STUDIO_LIVE_SUBSCRIPTION_MODELS=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_SUBSCRIPTION_MODELS"] != nil))
struct LiveSubscriptionModelsTests {
    @Test func codexListsItsModels() async throws {
        let models = try #require(await SubscriptionBackend.models(.codex))
        #expect(!models.isEmpty)
        #expect(models.allSatisfy { $0.context != nil && $0.efforts?.isEmpty == false })
        print(models.map { "\($0.id) \($0.context ?? 0)/\($0.maxContext ?? 0) \($0.efforts ?? [])" }.joined(separator: "\n"))
    }

    /// A real answer on this Mac's subscription with a model, effort and window chosen:
    /// `STUDIO_LIVE_SUBSCRIPTION=claude:opus` or `codex:gpt-6-luna`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_SUBSCRIPTION"] != nil), .timeLimit(.minutes(3)))
    func answersWithTheOptionsChosen() async throws {
        let spec = ProcessInfo.processInfo.environment["STUDIO_LIVE_SUBSCRIPTION"]!.split(separator: ":").map(String.init)
        let program = try #require(SubscriptionBackend.Program(rawValue: spec[0]))
        let context = program == .claude ? SubscriptionBackend.millionTokens : 272_000
        let request = ModelRequest(model: spec[1], system: "", messages: [.user("Reply with the single word OK.")], tools: [], maxTokens: 100, effort: "low", context: context)
        var answer = ""
        for try await event in SubscriptionBackend(program).stream(request) {
            if case .finished(let turn) = event { answer = turn.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined() }
        }
        print("answer:", answer)
        #expect(answer.uppercased().contains("OK"))
    }
}

/// This Mac, with a folder of fake programs first on the path.
private struct FakeProgramsHost: ProjectHost {
    var identity: String { "fakeprogramshost" }
    let bin: String
    let local = LocalHost()

    /// With only the stand-ins on the PATH and the home, as `launch` has it.
    func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput {
        try await local.run("export HOME='\(bin)' PATH='\(bin):/usr/bin:/bin'; " + command, in: folder, timeout: timeout)
    }
    func read(_ path: String) async throws -> Data { try await local.read(path) }
    func write(_ data: Data, to path: String) async throws { try await local.write(data, to: path) }
    func list(_ folder: String) async throws -> [String] { try await local.list(folder) }
    func start(_ script: String, in folder: String) -> RunningCommand { local.start(script, in: folder) }
    func launch(_ command: String, in folder: String) -> ProcessLaunch {
        ProcessLaunch(executable: "/bin/sh", arguments: ["-c", command], environment: ["PATH": bin + ":/usr/bin:/bin", "HOME": bin], directory: folder)
    }
    func tunnel(to address: String, port: Int) -> ProcessLaunch? { nil }
}

@Suite struct KeptSubscriptionTests {
    /// A Claude Code that answers each question on its input with its process id, the turn's number and how long
    /// the question was, and stays for the next.
    private func fakeClaude() throws -> URL {
        let bin = FileManager.default.temporaryDirectory.appending(path: "kept-bin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "claude")
        try """
        #!/bin/sh
        case " $* " in *" --input-format stream-json "*) ;; *) echo "not kept" >&2; exit 2 ;; esac
        n=0
        while IFS= read -r line; do
          n=$((n + 1))
          case "$line" in *'"fail"'*) printf '{"type":"result","subtype":"success","is_error":true,"result":"It broke."}\\n'; continue ;; esac
          case "$line" in *slow*) sleep 1 ;; esac
          printf '  {"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"%s turn %s of %s"}}}\\n' "$$" "$n" "${#line}"
          printf '{"type":"result","subtype":"success","result":"","usage":{"input_tokens":3,"output_tokens":2}}\\n'
          case "$line" in *'"bye"'*) exit 0 ;; esac
        done
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))
        return bin
    }

    private func answer(_ backend: SubscriptionBackend, _ messages: [ModelMessage], system: String = "S") async throws -> String {
        var answer = ""
        let request = ModelRequest(model: "sonnet", system: system, messages: messages, tools: [], maxTokens: 100)
        for try await event in backend.stream(request) {
            if case .finished(let turn) = event { answer = turn.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined() }
        }
        return answer
    }

    @Test(.timeLimit(.minutes(1))) func aConversationKeepsOneRunAndSendsOnlyTheNewQuestion() async throws {
        signal(SIGPIPE, SIG_IGN)
        let bin = try fakeClaude()
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions()
        let backend = SubscriptionBackend(.claude, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)

        let first = try await answer(backend, [.user("Hi")])
        let pid = try #require(first.split(separator: " ").first.map(String.init))
        #expect(first.hasPrefix("\(pid) turn 1 of "))
        // The same run, sent only the new question.
        let conversation: [ModelMessage] = [.user("Hi"), ModelMessage(role: .assistant, parts: [.text(first)]), .user("And?")]
        let second = try await answer(backend, conversation)
        #expect(second.hasPrefix("\(pid) turn 2 of "))
        let sentLength = Int(second.split(separator: " ").last ?? "") ?? 0
        #expect(sentLength < 100)
        #expect(sessions.count == 1)

        // A conversation told differently (summed up, edited) gets a run of its own with it all retold.
        let other = try await answer(backend, [.user("Something else"), ModelMessage(role: .assistant, parts: [.text("Earlier.")]), .user("And?")])
        #expect(!other.hasPrefix("\(pid) ") && other.contains(" turn 1 of "))
        // Other instructions too.
        let instructed = try await answer(backend, conversation + [ModelMessage(role: .assistant, parts: [.text(second)]), .user("More")], system: "T")
        #expect(instructed.contains(" turn 1 of "))
        // The first run still goes on with its conversation.
        let third = try await answer(backend, conversation + [ModelMessage(role: .assistant, parts: [.text(second)]), .user("More")])
        #expect(third.hasPrefix("\(pid) turn 3 of "))

        // A failed turn ends its run: the next starts afresh.
        let sofar = conversation + [ModelMessage(role: .assistant, parts: [.text(second)]), .user("More"),
                                    ModelMessage(role: .assistant, parts: [.text(third)])]
        await #expect(throws: SubscriptionError.self) { _ = try await answer(backend, sofar + [.user("fail")]) }
        let after = try await answer(backend, sofar + [.user("Again")])
        #expect(!after.hasPrefix("\(pid) ") && after.contains(" turn 1 of "))
        let kept = sessions.count
        #expect(kept <= sessions.limit)
    }

    @Test(.timeLimit(.minutes(1))) func runsPastTheLimitOrLeftUnusedEnd() async throws {
        signal(SIGPIPE, SIG_IGN)
        let bin = try fakeClaude()
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions(limit: 2, idleLimit: .milliseconds(300))
        let backend = SubscriptionBackend(.claude, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)
        for index in 0..<3 { _ = try await answer(backend, [.user("Conversation \(index)")]) }
        #expect(sessions.count == 2)
        try await Task.sleep(for: .milliseconds(2_000))
        #expect(sessions.count == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aRunThatIsAnsweringIsNeverEndedForAnother() async throws {
        signal(SIGPIPE, SIG_IGN)
        let bin = try fakeClaude()
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions(limit: 1)
        let backend = SubscriptionBackend(.claude, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)
        async let slow = answer(backend, [.user("slow one")])
        try await Task.sleep(for: .milliseconds(300))
        let quick = try await answer(backend, [.user("quick one")])
        #expect(quick.contains(" turn 1 of "))
        #expect(try await slow.contains(" turn 1 of "))
    }

    @Test(.timeLimit(.minutes(1))) func aKeptRunThatEndedIsReplacedForTheNextTurn() async throws {
        signal(SIGPIPE, SIG_IGN)
        let bin = try fakeClaude()
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions()
        let backend = SubscriptionBackend(.claude, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)
        let first = try await answer(backend, [.user("bye")])
        // Asked straight away, before the run's end may have been noticed.
        let next = try await answer(backend, [.user("bye"), ModelMessage(role: .assistant, parts: [.text(first)]), .user("Still there?")])
        #expect(next.contains(" turn 1 of "))
    }

    /// Two turns on this Mac's subscription in one kept run: `STUDIO_LIVE_KEPT=<model>` for Claude,
    /// `STUDIO_LIVE_KEPT=codex:<model>` for ChatGPT through Codex (`default` for the program's own).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_LIVE_KEPT"] != nil), .timeLimit(.minutes(3)))
    func aRealSubscriptionKeepsTheConversation() async throws {
        signal(SIGPIPE, SIG_IGN)
        let spec = ProcessInfo.processInfo.environment["STUDIO_LIVE_KEPT"]!
        let codex = spec.hasPrefix("codex:")
        let model = codex ? String(spec.dropFirst(6)) : spec
        let sessions = SubscriptionSessions()
        let backend = SubscriptionBackend(codex ? .codex : .claude, host: LocalHost(), sessions: sessions)
        func turn(_ messages: [ModelMessage]) async throws -> ModelTurn {
            let request = ModelRequest(model: model, system: "Answer in as few words as you can.", messages: messages, tools: [], maxTokens: 100)
            var last: ModelTurn?
            for try await event in backend.stream(request) { if case .finished(let turn) = event { last = turn } }
            return try #require(last)
        }
        func text(_ turn: ModelTurn) -> String { turn.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined() }
        let started = ContinuousClock.now
        let first = try await turn([.user("Remember the word PLUM. Reply with OK only.")])
        let firstTook = ContinuousClock.now - started
        print("first:", text(first), first.usage as Any, firstTook)
        let again = ContinuousClock.now
        let second = try await turn([.user("Remember the word PLUM. Reply with OK only."), ModelMessage(role: .assistant, parts: [.text(text(first))]),
                                     .user("Which word did I ask you to remember? Reply with the word only.")])
        print("second:", text(second), second.usage as Any, ContinuousClock.now - again)
        #expect(sessions.count == 1)
        #expect(text(second).uppercased().contains("PLUM"))
        sessions.closeAll()
    }

    /// A Codex app-server that answers each turn with its process id, the turn's number, the question's length and
    /// what the thread and turn were started with.
    private func fakeCodex() throws -> URL {
        let bin = FileManager.default.temporaryDirectory.appending(path: "kept-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appending(path: "codex")
        try #"""
        #!/usr/bin/python3
        import json, os, sys
        if sys.argv[1:] != ["app-server"]: sys.exit(2)
        thread, turns = {}, 0
        def send(message): sys.stdout.write(json.dumps(message) + "\n"); sys.stdout.flush()
        for line in sys.stdin:
            message = json.loads(line)
            method, params, ident = message.get("method"), message.get("params") or {}, message.get("id")
            if ident is None: continue
            if method == "initialize": send({"id": ident, "result": {"userAgent": "fake"}})
            elif method == "account/read": send({"id": ident, "result": {"account": {"type": "chatgpt"}}})
            elif method == "thread/start":
                thread = params
                send({"id": ident, "result": {"thread": {"id": "t1"}}})
            elif method == "turn/start":
                turns += 1
                text = params["input"][0]["text"]
                send({"id": ident, "result": {"turn": {"id": "u%d" % turns}}})
                if "fail" in text:
                    send({"method": "item/agentMessage/delta", "params": {"threadId": "t1", "delta": "Half an answer"}})
                    send({"method": "error", "params": {"threadId": "t1", "willRetry": False, "error": {"message": "It broke."}}})
                    send({"method": "turn/completed", "params": {"threadId": "t1", "turn": {"id": "u%d" % turns, "status": "failed", "error": {"message": "It broke."}}}})
                    continue
                said = "%d turn %d of %d · %s %s %s" % (os.getpid(), turns, len(text), thread.get("model"), params.get("effort"), thread.get("sandbox"))
                send({"method": "item/agentMessage/delta", "params": {"threadId": "t1", "delta": said}})
                # Two requests to the model in the turn, each counted as it ends.
                send({"method": "thread/tokenUsage/updated", "params": {"threadId": "t1", "tokenUsage": {"last": {"inputTokens": 4, "cachedInputTokens": 2, "outputTokens": 1}, "total": {"inputTokens": 10 * turns - 6, "cachedInputTokens": 4 * turns - 2, "outputTokens": 2 * turns - 1}}}})
                send({"method": "thread/tokenUsage/updated", "params": {"threadId": "t1", "tokenUsage": {"last": {"inputTokens": 6, "cachedInputTokens": 2, "outputTokens": 1}, "total": {"inputTokens": 10 * turns, "cachedInputTokens": 4 * turns, "outputTokens": 2 * turns}}}})
                send({"method": "turn/completed", "params": {"threadId": "t1", "turn": {"id": "u%d" % turns, "status": "completed"}}})
            else: send({"id": ident, "result": {}})
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))
        return bin
    }

    @Test(.timeLimit(.minutes(1))) func codexKeepsOneAppServerThreadForAConversation() async throws {
        signal(SIGPIPE, SIG_IGN)
        let bin = try fakeCodex()
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions()
        let backend = SubscriptionBackend(.codex, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)
        func turn(_ messages: [ModelMessage]) async throws -> ModelTurn {
            let request = ModelRequest(model: "gpt-6-luna", system: "Be brief.", messages: messages, tools: [], maxTokens: 100, effort: "low")
            var last: ModelTurn?
            for try await event in backend.stream(request) { if case .finished(let turn) = event { last = turn } }
            return try #require(last)
        }
        func text(_ turn: ModelTurn) -> String { turn.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined() }
        let first = try await turn([.user("Hi")])
        let pid = try #require(text(first).split(separator: " ").first.map(String.init))
        #expect(text(first).hasPrefix("\(pid) turn 1 of 2 · gpt-6-luna low read-only"))
        #expect(first.usage == TokenUsage(input: 10, output: 2, cached: 4))
        let conversation: [ModelMessage] = [.user("Hi"), ModelMessage(role: .assistant, parts: [.text(text(first))]), .user("And?")]
        let second = try await turn(conversation)
        #expect(text(second).hasPrefix("\(pid) turn 2 of 4 "))
        // The turn's tokens: both its requests, from the thread's total, not the last request's alone.
        #expect(second.usage == TokenUsage(input: 10, output: 2, cached: 4))
        // A server that went away while waiting is noticed, and the next turn starts another with the conversation.
        kill(try #require(Int32(pid)), SIGTERM)
        try await Task.sleep(for: .milliseconds(500))
        let afterward = conversation + [ModelMessage(role: .assistant, parts: [.text(text(second))])]
        let third = try await turn(afterward + [.user("Still there?")])
        #expect(!text(third).hasPrefix("\(pid) ") && text(third).contains(" turn 1 of "), "\(text(third))")
        // A failed turn is told as Codex said why, not with what it said before, and its run ends.
        do {
            _ = try await turn(afterward + [.user("Still there?"), ModelMessage(role: .assistant, parts: [.text(text(third))]), .user("fail")])
            Issue.record("The failed turn answered.")
        } catch {
            #expect(error.localizedDescription == "It broke.")
        }
        #expect(sessions.count == 0)
        sessions.closeAll()
    }

    @Test(.timeLimit(.minutes(1))) func aMissingCodexIsSaidToBe() async throws {
        let bin = FileManager.default.temporaryDirectory.appending(path: "kept-none-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        let sessions = SubscriptionSessions()
        let backend = SubscriptionBackend(.codex, host: FakeProgramsHost(bin: bin.path(percentEncoded: false)), sessions: sessions)
        do {
            for try await _ in backend.stream(ModelRequest(model: "default", system: "", messages: [.user("Hi")], tools: [], maxTokens: 100)) {}
            Issue.record("A missing Codex answered.")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Codex isn’t installed on this Mac."), "\(error.localizedDescription)")
        }
        #expect(sessions.count == 0)
    }
}
