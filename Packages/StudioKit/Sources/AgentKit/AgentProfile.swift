/// An agent the user can address as `@id`: its model, instructions, tools and limits.
public struct AgentProfile: Sendable, Equatable, Codable, Identifiable {
    /// The handle after `@`, such as "dev" or "reviewer".
    public var id: String
    public var displayName: String
    public var systemPrompt: String
    /// The model id the backend expects.
    public var model: String
    /// Names of the tools this agent may use; nil gives it every enabled tool.
    public var toolNames: [String]?
    /// Model turns per run before AI Studio stops the agent.
    public var maxSteps: Int
    public var maxTokens: Int

    public init(
        id: String,
        displayName: String,
        systemPrompt: String,
        model: String,
        toolNames: [String]? = nil,
        maxSteps: Int = 12,
        maxTokens: Int = 4096
    ) {
        self.id = id
        self.displayName = displayName
        self.systemPrompt = systemPrompt
        self.model = model
        self.toolNames = toolNames
        self.maxSteps = maxSteps
        self.maxTokens = maxTokens
    }

    /// The agent behind the ask panel when no other one is named.
    public static let general = AgentProfile(
        id: "default",
        displayName: "AI Studio",
        systemPrompt: """
        You are AI Studio, an assistant that lives on the user's Mac. Use the tools you have when they help, and say what you did. \
        To look at files, prefer read_file, list_files and spotlight_search to the shell; the user approves every shell command. \
        Answer in the language the user writes in.
        """,
        model: "",
        maxTokens: 16000
    )
}
