import AgentKit
import Foundation

/// `@dev fix the build` at the start of a message: the chat goes to that agent, with the rest as the message.
public enum Mention {
    public static func parse(_ text: String, agents: [String]) -> (agent: String, message: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.firstMatch(of: /^@([A-Za-z0-9_.-]+)[,:]?(?:\s+|$)/) else { return nil }
        let handle = String(match.1)
        guard let agent = agents.first(where: { $0.caseInsensitiveCompare(handle) == .orderedSame }) else { return nil }
        return (agent, String(trimmed[match.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Lets an agent hand a question to another and get back only its answer, as a colleague's: the other works
/// with its own tools (each still through the permission gate) and doesn't see this conversation.
public struct AskAgentTool: Tool {
    /// Runs `agent` on `question` to the end and returns its answer.
    public typealias Ask = @Sendable (_ agent: String, _ question: String) async throws -> String

    /// The agents it may ask, by handle, with what each does.
    let agents: [(handle: String, summary: String)]
    let ask: Ask

    /// Why it can't ask anyone now, or nil; kept in the list either way, as hand_off is.
    let refusal: @Sendable () async -> String?

    public init(agents: [(handle: String, summary: String)], refusal: @escaping @Sendable () async -> String? = { nil }, ask: @escaping Ask) {
        self.agents = agents
        self.refusal = refusal
        self.ask = ask
    }

    public var spec: ToolSpec {
        let list = agents.isEmpty ? "none now" : agents.map { "@\($0.handle)" + ($0.summary.isEmpty ? "" : " — \($0.summary)") }.joined(separator: "; ")
        return ToolSpec(
            name: "ask_agent",
            description: "Give another agent a self-contained question or job and wait for its answer, such as a review of a diff or a second opinion. It can't see this conversation, so include what it needs. Agents: \(list).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "agent": .object(["type": .string("string"), "description": .string("Its handle, such as review.")]),
                    "question": .object(["type": .string("string"), "description": .string("What to do or answer, with the context it needs.")]),
                ]),
                "required": .array([.string("agent"), .string("question")]),
            ]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        if let why = await refusal() { return ToolResult(why, isError: true) }
        let handle = (arguments["agent"]?.stringValue ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard let agent = agents.first(where: { $0.handle.caseInsensitiveCompare(handle) == .orderedSame })?.handle else {
            return ToolResult("No agent @\(handle). Agents: \(agents.map { "@" + $0.handle }.joined(separator: ", ")).", isError: true)
        }
        guard let question = arguments["question"]?.stringValue, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolResult("Missing argument: question.", isError: true)
        }
        do {
            let answer = try await ask(agent, question)
            return ToolResult(answer.isEmpty ? "@\(agent) gave no answer." : "@\(agent) answered:\n\(ContextBudget.report(answer))")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ToolResult("@\(agent) couldn't answer: \(error.localizedDescription)", isError: true)
        }
    }
}

/// Lets an agent pass the conversation on: when its answer ends, the named agent takes over with the note
/// as its instruction, as when the user writes `@name`.
public struct HandOffTool: Tool {
    /// Records the hand-off; the conversation carries it out when the turn ends.
    public typealias Record = @Sendable (_ agent: String, _ note: String) async -> Void

    let agents: [String]
    let record: Record
    /// Keep tool definitions stable while checking each assignment at call time.
    let repeats: @Sendable (String, String) async -> Bool
    let refusal: @Sendable () async -> String?

    public init(agents: [String],
                repeats: @escaping @Sendable (String, String) async -> Bool = { _, _ in false },
                refusal: @escaping @Sendable () async -> String? = { nil }, record: @escaping Record) {
        self.agents = agents
        self.repeats = repeats
        self.refusal = refusal
        self.record = record
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: "hand_off",
            description: "Pass this conversation to another agent when you finish this answer, such as to @review once the code is done. It sees the whole conversation; the note says what to do. Agents: \(agents.isEmpty ? "none now" : agents.map { "@" + $0 }.joined(separator: ", ")).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "agent": .object(["type": .string("string"), "description": .string("Its handle.")]),
                    "note": .object(["type": .string("string"), "description": .string("What it should do.")]),
                ]),
                "required": .array([.string("agent"), .string("note")]),
            ]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        if let why = await refusal() { return ToolResult(why, isError: true) }
        let handle = (arguments["agent"]?.stringValue ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard let agent = agents.first(where: { $0.caseInsensitiveCompare(handle) == .orderedSame }) else {
            return ToolResult("No agent @\(handle). Agents: \(agents.map { "@" + $0 }.joined(separator: ", ")).", isError: true)
        }
        let note = (arguments["note"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if await repeats(agent, note) { return ToolResult("Repeated hand-off without new instructions. Report progress or ask the user.", isError: true) }
        await record(agent, note)
        return ToolResult("@\(agent) takes over when you finish this answer; end it now.")
    }
}
