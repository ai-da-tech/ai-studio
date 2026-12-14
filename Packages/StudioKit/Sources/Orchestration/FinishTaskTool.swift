import AgentKit
import Foundation

/// Marks the agent's own task done — when the user said it is finished (the user, 2026-12-14: done is the user's
/// call, or the agent's when told so). Otherwise a finished turn leaves the task waiting for the user.
public struct FinishTaskTool: Tool {
    public static let name = "finish_task"
    let finish: @Sendable () async -> String?

    /// `finish` marks the task done; it returns why it couldn't, or nil.
    public init(finish: @escaping @Sendable () async -> String?) {
        self.finish = finish
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "Mark this task done. Only when the user has said the task is finished or asked you to close it — never on your own judgment that the work is complete; then your turn just ends and the user looks.",
            inputSchema: .object(["type": .string("object"), "properties": .object([:])]),
            risk: .write
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        if let problem = await finish() { return ToolResult(problem, isError: true) }
        return ToolResult("The task is done.")
    }
}
