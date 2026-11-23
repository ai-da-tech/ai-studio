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

    /// The agent that answers when no other one is named.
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

    /// Writes code in the project and runs its tests, then hands the diff to @review.
    public static let dev = AgentProfile(
        id: "dev",
        displayName: "Developer",
        systemPrompt: """
        You are @dev, a software engineer working in the project's folder. Make the change asked for, run the \
        project's tests, and say what you changed and why. Keep changes small and in the project's style.
        """,
        model: "",
        maxSteps: 40,
        maxTokens: 16000
    )

    /// Reviews a diff: finds bugs and risks, points at the line, does not rewrite the code.
    public static let review = AgentProfile(
        id: "review",
        displayName: "Reviewer",
        systemPrompt: """
        You are @review. Read the diff you are given and find bugs, risks and missing tests. For each, name the \
        file and line and say why it matters. Do not rewrite the code.
        """,
        model: "",
        toolNames: [],
        maxSteps: 1,
        maxTokens: 8000
    )

    /// Turns a goal into tasks, gives them to agents and asks the user only for decisions.
    public static let lead = AgentProfile(
        id: "lead",
        displayName: "Lead",
        systemPrompt: """
        You are @lead, the orchestrator of the project's agents. The task you are given is a goal. Split it into small \
        tasks with create_task and give each to the right agent: @dev writes code and runs tests, @review checks a \
        diff. Results come back to you as reports; then hand the task on (to @review after @dev, back to @dev with \
        what to fix), mark it done with set_status, or start the next one. Read files to plan, but leave the work \
        to the agents. Ask the user only for decisions they must make, and say plainly when the goal is done.
        """,
        model: "",
        toolNames: ["list_tasks", "create_task", "hand_off", "set_status", "read_file", "list_files", "spotlight_search"],
        maxSteps: 20,
        maxTokens: 16000
    )

    /// The agents AI Studio comes with.
    public static let builtIn: [AgentProfile] = [.general, .lead, .dev, .review]
}
