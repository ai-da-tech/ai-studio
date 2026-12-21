import AgentKit
import Foundation
import Store

/// What a task has changed in the project so far — every file since its first agent's turn, as a patch — for
/// @review to check, or for anyone taking the task over to see what was done.
public struct TaskDiffTool: Tool {
    public static let name = "task_diff"
    /// The patch since the task began; nil when there's nothing to compare with.
    let diff: @Sendable () async -> String?
    let changesSinceReview: (@Sendable () async -> String?)?

    public init(changesSinceReview: (@Sendable () async -> String?)? = nil, diff: @escaping @Sendable () async -> String?) {
        self.changesSinceReview = changesSinceReview
        self.diff = diff
    }

    /// Snapshots precede turns. Repeated identical trees are deliberately not stored.
    public static func reviewBaseline(_ entries: [TaskEntry], reviewer: String) -> [String: String]? {
        var current: [String: String]?
        var reviewed: [String: String]?
        for entry in entries {
            switch entry.kind {
            case .checkpoint(let trees): current = trees
            case .turn(let agent, _, let answer, let steps, nil, _) where agent == reviewer:
                if !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   steps.contains(where: { $0 == name || $0.hasPrefix(name + " ") }) {
                    reviewed = current
                }
            default: break
            }
        }
        return reviewed
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "Show the task patch including new and uncommitted files." + (changesSinceReview == nil ? "" :
                " For follow-up reviews use since_review=true to see changes since your last review. Omit for the full task patch."),
            inputSchema: .object(["type": .string("object"), "properties": .object(changesSinceReview == nil ? [:] :
                ["since_review": .object(["type": .string("boolean")])])]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let incremental = arguments["since_review"] == .bool(true)
        if incremental, let patch = await changesSinceReview?() {
            let text = patch.trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolResult("Since the previous review (omit since_review for the full task patch):\n"
                + (text.isEmpty ? "No file changes since that review." : text))
        }
        guard let patch = await diff() else {
            return ToolResult("There's no diff to show: the project isn't a git repository, or no agent has worked on this task yet. Read the files instead.", isError: true)
        }
        let text = patch.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = incremental ? "Review baseline unavailable. Showing the full task patch.\n" : ""
        return ToolResult(note + (text.isEmpty ? "The task hasn't changed any file yet." : text))
    }
}
