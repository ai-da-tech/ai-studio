import AgentKit
import Foundation

/// `flag_for_user`: an automation's run says its answer needs the user — something stuck, failed or waiting on
/// them — so its task waits in the Inbox instead of going to the Feed as done. Only automations' runs have it: a
/// task the user started is theirs again after every turn anyway.
public struct FlagForUserTool: Tool {
    public static let name = "flag_for_user"
    let flag: @Sendable (String) async -> Void

    /// `flag` keeps the reason for when the run's turn ends.
    public init(flag: @escaping @Sendable (String) async -> Void) {
        self.flag = flag
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: Self.name,
            description: "This run's answer needs the user: something to act on — stuck, overdue, failed, waiting on them. Its task then waits in the user's Inbox instead of only showing in the Feed. Say in one line what needs them; don't call it when all is well.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["reason": .object(["type": .string("string"), "description": .string("What needs the user, in one line.")])]),
                "required": .array([.string("reason")]),
            ]),
            risk: .read
        )
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let reason = (arguments["reason"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return ToolResult("Say in one line what needs the user.", isError: true) }
        await flag(reason)
        return ToolResult("Flagged: when this answer ends, the task waits in the user's Inbox.")
    }
}
