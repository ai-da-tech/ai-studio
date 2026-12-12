import AgentKit
import Environments
import Foundation
import Synchronization

/// Claude Code or Codex kept running for a conversation used as a model by subscription: Claude Code takes its
/// questions one after another on its input (`--input-format stream-json`), Codex in one thread of its
/// `app-server`, so a turn starts no program and the model keeps the conversation as real turns — its prompt cache
/// reaching all of it — instead of a flattened retelling.
/// A conversation is known by what was said in it: a request whose earlier turns are exactly those a kept run
/// answered goes to that run with its new question only; anything else (an edited, summed-up or new conversation,
/// another model or instructions) starts a run of its own with the conversation retold, as a per-turn run does.
/// A turn's events are told in Claude Code's stream-json words, which `SubscriptionReader` reads, Codex's too.
final class SubscriptionSession: Sendable {
    /// A turn's text as it went: who said it and what.
    struct Said: Equatable, Sendable {
        let role: ModelMessage.Role
        let text: String
    }

    /// What the run is: Claude Code's standard input and output, or a Codex app-server's thread.
    enum Run: Sendable {
        case claude(ProcessChannel)
        case codex(CodexAppServerSession, effort: String?)
    }

    let key: String
    let run: Run
    private let state = Mutex(State())

    private struct State {
        var said: [Said] = []
        var turn: AsyncStream<JSONValue>.Continuation?
        var busy = false
        var ended = false
        var lastUsed = ContinuousClock.now
        var errors = ""
    }

    convenience init(key: String, channel: ProcessChannel) {
        self.init(key: key, run: .claude(channel))
    }

    init(key: String, run: Run) {
        self.key = key
        self.run = run
        guard case .claude(let channel) = run else {
            if case .codex(let codex, _) = run {
                // An app-server that went away while waiting isn't claimed for the next turn. During a turn only
                // that is marked: the turn's own task ends it once its last words are out.
                Task { [weak self] in await codex.whenEnded { [weak self] in self?.serverGone() } }
            }
            return
        }
        Task { [weak self, channel] in
            var buffer = Data()
            for await chunk in channel.incoming {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    guard line.first == UInt8(ascii: "{"), let event = try? JSONValue(json: line) else { continue }
                    _ = self?.state.withLock { $0.turn?.yield(event) }
                }
            }
            self?.ended()
        }
        Task { [weak self, channel] in
            for await chunk in channel.diagnostics {
                self?.state.withLock { state in
                    state.errors = String((state.errors + chunk).suffix(4_000))
                }
            }
        }
    }

    private func serverGone() {
        state.withLock { state in
            state.ended = true
            guard !state.busy else { return }
            state.turn?.finish()
            state.turn = nil
        }
    }

    private func ended() {
        state.withLock { state in
            state.ended = true
            state.turn?.finish()
            state.turn = nil
        }
    }

    /// Codex's updates of a turn in Claude Code's words: its message and reasoning as they come, then the result
    /// with the turn's tokens — or what went wrong: `failure`, else what it said before it stopped.
    static func claudeEvents(_ update: AgentUpdate, usage: inout TokenUsage?, said: inout String, failure: String? = nil) -> JSONValue? {
        func delta(_ kind: String, _ field: String, _ text: String) -> JSONValue {
            .object(["type": .string("stream_event"), "event": .object([
                "type": .string("content_block_delta"),
                "delta": .object(["type": .string(kind), .init(field): .string(text)]),
            ])])
        }
        switch update {
        case .message(let text):
            said += text
            return delta("text_delta", "text", text)
        case .thought(let text):
            return delta("thinking_delta", "thinking", text)
        case .usage(let used):
            // Each is what was spent since the last.
            usage = usage.map { $0 + used } ?? used
            return nil
        case .finished(let reason):
            var result: [String: JSONValue] = ["type": .string("result")]
            if reason == "end_turn" {
                result["subtype"] = .string("success")
            } else {
                result["subtype"] = .string("error")
                result["is_error"] = .bool(true)
                let words = (failure ?? said).trimmingCharacters(in: .whitespacesAndNewlines)
                result["result"] = .string(words.isEmpty ? "Codex ended the turn: \(reason)." : words)
            }
            if let usage {
                result["usage"] = .object(["input_tokens": .number(Double(usage.input - usage.cached)),
                                           "cache_read_input_tokens": .number(Double(usage.cached)),
                                           "output_tokens": .number(Double(usage.output))])
            }
            return .object(result)
        default:
            return nil
        }
    }

    var said: [Said] { state.withLock { $0.said } }
    var isBusy: Bool { state.withLock { $0.busy } }
    /// Whether it has answered one question only — a summary, a call's question, a colleague's — and may well
    /// never be asked again.
    var isOneShot: Bool { state.withLock { $0.said.count <= 2 } }
    var isEnded: Bool { state.withLock { $0.ended } }
    var errors: String { state.withLock { $0.errors } }
    /// How long it has waited unused; none while it answers.
    var idle: Duration { state.withLock { $0.busy ? .zero : ContinuousClock.now - $0.lastUsed } }

    /// Takes the run for a turn when it is free, still running and has said exactly `history`.
    func claim(after history: [Said]) -> Bool {
        state.withLock { state in
            guard !state.busy, !state.ended, state.said == history else { return false }
            state.busy = true
            return true
        }
    }

    /// Sends one question and gives the run's events until it ends or the turn is let go.
    func ask(_ text: String) throws -> AsyncStream<JSONValue> {
        let (events, continuation) = AsyncStream.makeStream(of: JSONValue.self)
        let ended = state.withLock { state in
            state.turn = continuation
            // What it says on standard error from here on is this turn's.
            state.errors = ""
            return state.ended
        }
        if ended { continuation.finish() }
        switch run {
        case .claude(let channel):
            let line = JSONValue.object([
                "type": .string("user"),
                "message": .object(["role": .string("user"), "content": .string(text)]),
            ])
            try channel.send(line.json() + Data("\n".utf8))
        case .codex(let codex, let effort):
            Task { [weak self] in
                var usage: TokenUsage?
                var said = ""
                do {
                    for await update in try await codex.prompt(text, effort: effort) {
                        var failure: String?
                        if case .finished(let reason) = update, reason != "end_turn" { failure = await codex.lastError }
                        if let event = Self.claudeEvents(update, usage: &usage, said: &said, failure: failure) {
                            _ = self?.state.withLock { $0.turn?.yield(event) }
                        }
                        // Its server went away: the run is over.
                        if case .finished("ended") = update { self?.ended() }
                    }
                } catch {
                    self?.ended()
                }
            }
        }
        return events
    }

    /// The turn is over and answered: the run now holds `said` and is free for the next.
    func answered(_ said: [Said]) {
        state.withLock { state in
            state.turn?.finish()
            state.turn = nil
            state.said = said
            state.busy = false
            state.lastUsed = .now
        }
    }

    func close() {
        ended()
        switch run {
        case .claude(let channel): channel.close()
        case .codex(let codex, _): Task { await codex.close() }
        }
    }
}

/// The kept runs: a few, each ended after a while unused.
final class SubscriptionSessions: Sendable {
    static let shared = SubscriptionSessions()

    /// How many runs are kept at once — about one per conversation in use — and how long one waits unused.
    let limit: Int
    let idleLimit: Duration
    private let sessions = Mutex<[SubscriptionSession]>([])

    init(limit: Int = 4, idleLimit: Duration = .seconds(600)) {
        self.limit = limit
        self.idleLimit = idleLimit
    }

    /// A free run under `key` that has said `history`, taken for the turn; nil when there is none.
    func claim(_ key: String, after history: [SubscriptionSession.Said]) -> SubscriptionSession? {
        let (found, stale) = sessions.withLock { sessions -> (SubscriptionSession?, [SubscriptionSession]) in
            let stale = sessions.filter { $0.isEnded || $0.idle > limit(for: $0) }
            sessions.removeAll { session in stale.contains { $0 === session } }
            return (sessions.first { $0.key == key && $0.claim(after: history) }, stale)
        }
        for session in stale { session.close() }
        return found
    }

    /// How long a run may wait unused: a one-question run a few minutes, a conversation's the idle limit.
    func limit(for session: SubscriptionSession) -> Duration {
        session.isOneShot ? min(idleLimit, .seconds(180)) : idleLimit
    }

    /// Keeps a new run, ending free ones past the limit — one-question runs first, then the least recently used.
    /// A run that is answering is never ended for another: past the limit with all busy, there are more for a while.
    func keep(_ session: SubscriptionSession) {
        let dropped = sessions.withLock { sessions -> [SubscriptionSession] in
            sessions.append(session)
            guard sessions.count > limit else { return [] }
            let free = sessions.filter { $0 !== session && !$0.isBusy }.sorted { a, b in
                a.isOneShot != b.isOneShot ? a.isOneShot : a.idle > b.idle
            }
            let gone = Array(free.prefix(sessions.count - limit))
            sessions.removeAll { session in gone.contains { $0 === session } }
            return gone
        }
        for session in dropped { session.close() }
    }

    func drop(_ session: SubscriptionSession) {
        sessions.withLock { $0.removeAll { $0 === session } }
        session.close()
    }

    /// Ends a run left unused for the idle limit, so a conversation put aside holds no program.
    func endWhenIdle(_ session: SubscriptionSession) {
        let wait = limit(for: session)
        Task { [weak self, weak session] in
            try? await Task.sleep(for: wait + .seconds(1))
            guard let self, let session, session.idle >= self.limit(for: session) else { return }
            self.drop(session)
        }
    }

    var count: Int { sessions.withLock { $0.count } }

    /// Ends every kept run.
    func closeAll() {
        for session in sessions.withLock({ sessions in defer { sessions = [] }; return sessions }) { session.close() }
    }
}
