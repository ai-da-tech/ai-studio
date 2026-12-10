import AgentKit
import Foundation

/// What a task has changed in the project so far — every file since its first agent's turn, as a patch — for
/// @review to check, or for anyone taking the task over to see what was done.
public struct TaskDiffTool: Tool {
    public static let name = "task_diff"
    /// The patch since the task began; nil when there's nothing to compare with.
    let diff: @Sendable () async -> String?

    public init(diff: @escaping @Sendable () async -> String?) {
        self.diff = diff
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "Show what this task has changed in the project since it began: a summary of the files, then the patch, new files included, whether committed or not.",
            inputSchema: .object(["type": .string("object"), "properties": .object([:])]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let patch = await diff() else {
            return ToolResult("There's no diff to show: the project isn't a git repository, or no agent has worked on this task yet. Read the files instead.", isError: true)
        }
        let text = patch.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(text.isEmpty ? "The task hasn't changed any file yet." : text)
    }
}
