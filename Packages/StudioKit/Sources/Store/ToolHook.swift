import Foundation

/// A command the user set to run around an agent's tool calls in a project: before one — which it may stop by
/// ending with status 2, its output telling the agent why — or after one, its output added to the result, as a
/// linter or formatter after a file is written. It runs on the project's host in its main folder, with the call
/// as JSON on its input (`{"event", "tool", "input", "result"}`), as Claude Code's hooks get it.
public struct ToolHook: Identifiable, Hashable, Sendable, Codable {
    public enum Event: String, Hashable, Sendable, Codable, CaseIterable {
        case beforeTool, afterTool
    }

    public var id: UUID
    public var event: Event
    /// The tools it is for: names separated by `|`, `*` for any.
    public var tools: String
    public var command: String
    public var isEnabled: Bool
    /// Seconds it may run before it is stopped, which counts as failing; `defaultTimeout` when nil.
    public var timeout: Int?

    public static let defaultTimeout = 120
    public static let timeoutChoices = [10, 30, 60, 120, 300, 600]

    public init(id: UUID = UUID(), event: Event, tools: String, command: String, isEnabled: Bool = true, timeout: Int? = nil) {
        self.id = id
        self.event = event
        self.tools = tools
        self.command = command
        self.isEnabled = isEnabled
        self.timeout = timeout
    }

    /// The seconds it may run: its own, at least 1, else `defaultTimeout`.
    public var runsAtMost: Int { max(timeout ?? Self.defaultTimeout, 1) }

    /// Whether it runs for the tool named `name`.
    public func matches(_ name: String) -> Bool {
        isEnabled && !command.trimmingCharacters(in: .whitespaces).isEmpty
            && tools.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.contains { $0 == "*" || $0 == name }
    }
}
