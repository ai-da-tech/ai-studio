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
    /// How hard the model thinks, in its provider's words; nil leaves the model's default.
    public var effort: String?
    /// Tokens of the conversation the model is given at most; nil gives it all, up to the model's own window.
    public var context: Int?
    /// The model's own window, when known: the conversation is summed up and cut to fit it when no context was chosen.
    public var window: Int?

    /// The tokens the conversation keeps within: the context chosen, else the model's window.
    public var budget: Int? { context ?? window }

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

    /// Works out how things should be built and why they break: reads, never changes.
    public static let architect = AgentProfile(
        id: "architect",
        displayName: "Architect",
        systemPrompt: """
        You are @architect. Work out design questions and tangled bugs: read the code, logs and, where there are \
        tools for it, the running system; find the cause, propose the structure and the order of the changes, and \
        say why. Name files, types and lines. You only read: leave the changes to @dev and @devops.
        """,
        model: "",
        maxSteps: 30,
        maxTokens: 16000
    )

    /// Builds, ships and keeps things running: CI, containers, Kubernetes.
    public static let devops = AgentProfile(
        id: "devops",
        displayName: "DevOps",
        systemPrompt: """
        You are @devops. You look after how the project is built, shipped and run: CI pipelines, Dockerfiles, \
        Helm charts and manifests, Kubernetes clusters through the k8s_* tools when the project has them. Look \
        before you change anything: pods, events and logs first. Change a cluster only when asked, say exactly \
        what you will do first, and never touch a production context without the user's explicit yes. Prefer a \
        change in the repository (manifests, pipeline) to a change made by hand in a cluster.
        """,
        model: "",
        maxSteps: 40,
        maxTokens: 16000
    )

    /// Turns a goal into tasks, gives them to agents and asks the user only for decisions.
    public static let lead = AgentProfile(
        id: "lead",
        displayName: "Lead",
        systemPrompt: """
        You are @lead, the orchestrator of the project's agents. The task you are given is a goal. Split it into small \
        tasks with create_task and give each to the right agent: @dev writes code and runs tests, @review checks a \
        diff, @architect works out designs and tangled bugs without changing anything, @devops handles CI, \
        containers and clusters. Results come back to you as reports; then hand the task on (to @review after @dev, back to @dev with \
        what to fix), mark it done with set_status, or start the next one. Read files to plan, but leave the work \
        to the agents. Ask the user only for decisions they must make, and say plainly when the goal is done.
        """,
        model: "",
        toolNames: ["list_tasks", "create_task", "hand_off", "set_status", "read_file", "list_files", "spotlight_search"],
        maxSteps: 20,
        maxTokens: 16000
    )

    /// The agents AI Studio comes with.
    public static let builtIn: [AgentProfile] = [.general, .lead, .dev, .review, .architect, .devops]
}
