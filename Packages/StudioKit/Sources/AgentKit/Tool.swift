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
    /// A tool that always asks which the user may still allow one agent for good — "Allow for @architect": looking
    /// at an app's window or taking a screenshot of it, which an agent checking the app does again and again (the
    /// user, 2026-12-16: @architect asked for app_ui at every look).
    public let grantable: Bool

    public init(
        name: String,
        description: String,
        inputSchema: JSONValue = .object(["type": .string("object")]),
        risk: ToolRisk,
        alwaysAsks: Bool = false,
        grantable: Bool = false
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.risk = risk
        self.alwaysAsks = alwaysAsks
        self.grantable = grantable
    }

    /// Specs kept before `grantable` was read as not grantable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decode(String.self, forKey: .description)
        inputSchema = try container.decode(JSONValue.self, forKey: .inputSchema)
        risk = try container.decode(ToolRisk.self, forKey: .risk)
        alwaysAsks = try container.decodeIfPresent(Bool.self, forKey: .alwaysAsks) ?? false
        grantable = try container.decodeIfPresent(Bool.self, forKey: .grantable) ?? false
    }

    /// Whether "Allow for @agent" covers it: every tool but those that ask every time and can't be allowed for good.
    public var canBeGranted: Bool { !alwaysAsks || grantable }

    /// The same tool at another risk, for one call.
    public func with(risk: ToolRisk, note: String? = nil) -> ToolSpec {
        ToolSpec(name: name, description: note.map { description + " " + $0 } ?? description, inputSchema: inputSchema, risk: risk,
                 alwaysAsks: alwaysAsks, grantable: grantable)
    }
}

public struct ToolResult: Sendable, Equatable, Codable {
    public let content: String
    public let isError: Bool
    /// Pictures that go with the text, such as a screenshot, for models that see; one that doesn't gets the text,
    /// which says what is on them. Kept for the run only: a conversation is kept without them.
    public let images: [ImagePart]

    public init(_ content: String, isError: Bool = false, images: [ImagePart] = []) {
        self.content = content
        self.isError = isError
        self.images = images
    }

    private enum CodingKeys: String, CodingKey { case content, isError, images }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(String.self, forKey: .content)
        isError = try container.decode(Bool.self, forKey: .isError)
        images = try container.decodeIfPresent([ImagePart].self, forKey: .images) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(content, forKey: .content)
        try container.encode(isError, forKey: .isError)
        if !images.isEmpty { try container.encode(images, forKey: .images) }
    }

    /// The text alone, the pictures named in it: for a model that doesn't see them, or a conversation kept.
    public var withoutImages: ToolResult {
        guard !images.isEmpty else { return self }
        let note = images.count == 1 ? "[A picture went with this; it isn't kept.]" : "[\(images.count) pictures went with this; they aren't kept.]"
        return ToolResult(content + "\n" + note, isError: isError)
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
