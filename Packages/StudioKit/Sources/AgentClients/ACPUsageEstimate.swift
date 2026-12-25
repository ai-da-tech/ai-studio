import AgentKit
import Foundation

/// What an ACP agent spends, guessed from what passes through the protocol while a turn runs: ACP tells a turn's
/// tokens only in its answer, if at all. Each call to the model reads the whole conversation and writes what the
/// agent says next; a call is taken to start when the agent speaks again after a tool returned (or a turn began).
/// The conversation's size is the agent's own gauge where it sends one (`usage_update`), else counted from the
/// characters it has seen, about four to a token, over a base for the agent's instructions and tools.
public struct ACPUsageEstimate: Sendable, Equatable {
    /// Tokens of instructions and tool definitions an agent sends with every call, before any conversation.
    public static let base = 12_000
    static let charactersPerToken = 4

    /// The conversation's size the agent last told, and the characters seen since.
    private var gauge: Int?
    private var sinceGauge = 0
    /// Every character the session has seen, for when there is no gauge.
    private var seen = 0
    private var callStarts = true
    /// What the agent said that isn't counted yet as written.
    private var unsaid = 0

    public init() {}

    /// The conversation as the next call reads it, in tokens.
    public var context: Int {
        if let gauge { return gauge + sinceGauge / Self.charactersPerToken }
        return Self.base + seen / Self.charactersPerToken
    }

    /// A turn's question: the next thing the agent says starts a call.
    public mutating func asked(_ characters: Int) {
        add(characters)
        callStarts = true
    }

    /// The agent said something (text, thinking, a tool call's input): a call starts if one ended. Gives what that
    /// call reads, once, when it starts.
    public mutating func said(_ characters: Int) -> TokenUsage? {
        var read: TokenUsage?
        if callStarts {
            callStarts = false
            read = TokenUsage(input: context, output: 0)
        }
        add(characters)
        unsaid += characters
        return read
    }

    /// A tool's result went back to the agent: what it said is written, and the next thing it says is a new call.
    public mutating func returned(_ characters: Int) -> TokenUsage? {
        let written = flush()
        add(characters)
        callStarts = true
        return written
    }

    /// What the agent wrote and isn't counted yet: at a tool's return and at the turn's end.
    public mutating func flush() -> TokenUsage? {
        let tokens = unsaid / Self.charactersPerToken
        guard tokens > 0 else { return nil }
        unsaid -= tokens * Self.charactersPerToken
        return TokenUsage(input: 0, output: tokens)
    }

    /// The prompt's measured output includes the final text still waiting for a tool result.
    public mutating func reportedUsage() {
        unsaid = 0
    }

    /// The agent's own count of the conversation (ACP's `usage_update`): it replaces the guess.
    public mutating func told(used: Int) {
        guard used > 0 else { return }
        gauge = used
        sinceGauge = 0
    }

    private mutating func add(_ characters: Int) {
        seen += characters
        sinceGauge += characters
    }
}
