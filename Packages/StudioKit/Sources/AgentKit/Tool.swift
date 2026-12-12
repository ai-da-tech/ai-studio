/// How much harm a tool can do, which decides whether AI Studio asks before running it.
public enum ToolRisk: String, Sendable, Codable, Comparable, CaseIterable {
    /// Looks without changing anything: reading files, `git log`, a screenshot.
    case read
    /// Changes something on this Mac: writing a file, a commit.
    case write
    /// Reaches other people or systems: sending a message, `git push`, running a shell command.
    case external

    public static func < (lhs: ToolRisk, rhs: ToolRisk) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// What the model is told about a tool.
public struct ToolSpec: Sendable, Equatable, Codable {
    public let name: String
    public let description: String
    /// JSON Schema of the arguments.
    public let inputSchema: JSONValue
    public let risk: ToolRisk
    /// Asks before every call, whatever the risk and whatever the user allowed before:
    /// the shell, which can do anything, and the screenshot, which sees everything on screen.
    public let alwaysAsks: Bool

    public init(
        name: String,
        description: String,
        inputSchema: JSONValue = .object(["type": .string("object")]),
        risk: ToolRisk,
        alwaysAsks: Bool = false
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.risk = risk
        self.alwaysAsks = alwaysAsks
    }

    /// The same tool at another risk, for one call.
    public func with(risk: ToolRisk, note: String? = nil) -> ToolSpec {
        ToolSpec(name: name, description: note.map { description + " " + $0 } ?? description, inputSchema: inputSchema, risk: risk, alwaysAsks: alwaysAsks)
    }
}

public struct ToolResult: Sendable, Equatable, Codable {
    public let content: String
    public let isError: Bool

    public init(_ content: String, isError: Bool = false) {
        self.content = content
        self.isError = isError
    }
}

/// Something the agent can do: a built-in action, an MCP server's tool or another agent.
public protocol Tool: Sendable {
    var spec: ToolSpec { get }
    /// The spec the permission gate judges this call by: a tool whose risk depends on its arguments, such as
    /// reading past the project's folders, raises it here. The tool's own `spec` by default.
    func spec(for arguments: JSONValue) -> ToolSpec
    func call(_ arguments: JSONValue) async throws -> ToolResult
    /// Whether its full description may wait until the agent loads it (`ToolLoading`): an MCP server's tools,
    /// which can be dozens with long schemas, sent with every step whether used or not.
    var deferrable: Bool { get }
    /// Whether this call must not run beside others even though its risk is `read`: subagents with writing jobs,
    /// whose own tools change files.
    func runsAlone(_ arguments: JSONValue) -> Bool
}

extension Tool {
    public func spec(for arguments: JSONValue) -> ToolSpec { spec }
    public var deferrable: Bool { false }
    public func runsAlone(_ arguments: JSONValue) -> Bool { false }
}
