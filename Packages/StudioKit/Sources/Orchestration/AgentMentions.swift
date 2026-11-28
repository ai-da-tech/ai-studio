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

    public init(agents: [(handle: String, summary: String)], ask: @escaping Ask) {
        self.agents = agents
        self.ask = ask
    }

    public var spec: ToolSpec {
        let list = agents.map { "@\($0.handle)" + ($0.summary.isEmpty ? "" : " — \($0.summary)") }.joined(separator: "; ")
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
        let handle = (arguments["agent"]?.stringValue ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard let agent = agents.first(where: { $0.handle.caseInsensitiveCompare(handle) == .orderedSame })?.handle else {
            return ToolResult("No agent @\(handle). Agents: \(agents.map { "@" + $0.handle }.joined(separator: ", ")).", isError: true)
        }
        guard let question = arguments["question"]?.stringValue, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolResult("Missing argument: question.", isError: true)
        }
        do {
            let answer = try await ask(agent, question)
            return ToolResult(answer.isEmpty ? "@\(agent) gave no answer." : "@\(agent) answered:\n\(answer)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ToolResult("@\(agent) couldn't answer: \(error.localizedDescription)", isError: true)
        }
    }
}
