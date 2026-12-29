import Foundation

/// One of a project's own agents: who it is, what it runs on and when the lead should call it.
/// A project with a team works through its lead (`isCoordinator`); one without keeps the built-in agents it picked.
public struct ProjectAgent: Identifiable, Hashable, Sendable, Codable {
    public enum Tools: String, Hashable, Sendable, Codable, CaseIterable {
        /// Every tool the project offers.
        case all
        /// Only those that read; nothing it does changes anything.
        case readOnly
        /// No tools: it answers from what it is told.
        case none
    }

    public enum Tier: String, Hashable, Sendable, Codable, CaseIterable {
        case free, cheap, standard
        /// Paid per use: a last resort, each call approved by the user.
        case paid
    }

    public var id: UUID
    /// After `@`, such as `planner`.
    public var handle: String
    /// Its instructions.
    public var role: String
    /// A provider's id (`openAI`, `deepSeek`, `llamaCpp`…), empty for the one chosen in Settings.
    public var provider: String
    /// The model on that provider, empty for its default.
    public var model: String
    public var tools: Tools
    /// When the coordinator should call it, in a line.
    public var whenToCall: String
    public var tier: Tier
    /// Holds the task's conversation and calls the others; one per team.
    public var isCoordinator: Bool
    public var maxSteps: Int
    /// Calls a day at most, for paid agents.
    public var dailyLimit: Int
    /// How hard its model thinks, in its provider's words (`low`, `high`…); nil or empty for the provider's setting.
    public var effort: String?
    /// The mode its conversations start in (`manual`, `acceptEdits`, `plan`, `auto`); nil for the one its role suggests.
    public var mode: String?

    public init(id: UUID = UUID(), handle: String, role: String, provider: String = "", model: String = "", tools: Tools = .all,
                whenToCall: String = "", tier: Tier = .standard, isCoordinator: Bool = false, maxSteps: Int = 30, dailyLimit: Int = 20) {
        self.id = id
        self.handle = handle
        self.role = role
        self.provider = provider
        self.model = model
        self.tools = tools
        self.whenToCall = whenToCall
        self.tier = tier
        self.isCoordinator = isCoordinator
        self.maxSteps = maxSteps
        self.dailyLimit = dailyLimit
    }

    /// A handle as typed: letters, digits, `-` and `_`, without `@`, lower-cased.
    public static func handle(from text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }
}

/// Ready-made teams a project starts from, then changes as it likes.
public enum TeamTemplate: String, CaseIterable, Sendable, Identifiable {
    /// One coordinator that does everything itself.
    case single
    /// A coordinator, a planner for hard tasks and a reviewer.
    case trio
    /// A strong coordinator with a planner, an architect, a paid specialist for dead ends and cheap workers.
    case ladder
    case development, inspection, bugfix, release

    public var id: Self { self }

    public var agents: [ProjectAgent] {
        let coordinator = ProjectAgent(
            handle: "lead",
            role: "You are the project's lead: you hold the conversation with the user, gather context, plan the work, give parts of it to the team, put their results together and make hard code changes yourself.",
            whenToCall: "Leads the project: holds every task's conversation.", isCoordinator: true, maxSteps: 40
        )
        let planner = ProjectAgent(
            handle: "planner", role: "You are @planner. Write a step-by-step plan for the task you are given: what to change, in which order, how to check it. Don't change anything.",
            tools: .readOnly, whenToCall: "At the start of a complex task, to write a step-by-step plan.", maxSteps: 12
        )
        let reviewer = ProjectAgent(
            handle: "reviewer", role: "You are @reviewer. Read the change you are told about and find bugs, risks and missing tests; name the file and line. Don't rewrite the code.",
            tools: .readOnly, whenToCall: "After a change, to review its diff.", tier: .cheap, maxSteps: 12
        )
        switch self {
        case .development, .inspection, .bugfix, .release:
            let dev = ProjectAgent(handle: "dev", role: "Implement the requested change and verify it with targeted tests.",
                                   whenToCall: "Implementation and tests.", maxSteps: 40)
            let review = ProjectAgent(handle: "review", role: "Check the diff for regressions and report evidence by file and line.",
                                      tools: .readOnly, whenToCall: "Review before acceptance.", maxSteps: 20)
            if self == .inspection { return [coordinator, planner, review] }
            if self == .bugfix {
                let architect = ProjectAgent(handle: "architect", role: "Trace the failure and propose a minimal fix and a regression test.",
                                             tools: .readOnly, whenToCall: "Root cause analysis.", maxSteps: 20)
                return [coordinator, architect, dev, review]
            }
            if self == .release {
                let ops = ProjectAgent(handle: "devops", role: "Check CI and prepare a release. Publish or deploy only with explicit user approval.",
                                       whenToCall: "Release readiness and approved releases.", maxSteps: 30)
                return [coordinator, dev, review, ops]
            }
            return [coordinator, dev, review]
        case .single:
            return [coordinator]
        case .trio:
            return [coordinator, planner, reviewer]
        case .ladder:
            return [
                coordinator, planner,
                ProjectAgent(handle: "architect", role: "You are @architect. Work out deep design questions and tangled bugs: read the code, find the cause, propose the structure. Explain why.",
                             tools: .readOnly, whenToCall: "For deep architecture questions and tangled bugs.", maxSteps: 20),
                ProjectAgent(handle: "devops", role: "You are @devops. Look after how the project is built, shipped and run: CI, containers, Kubernetes through the k8s_* tools. Look before you change anything; change a cluster only when asked, and never production without the user's yes.",
                             whenToCall: "CI, Docker, deployments and Kubernetes: why a pod fails, what a pipeline does.", maxSteps: 30),
                ProjectAgent(handle: "paid-specialist", role: "You are the paid specialist, called as a last resort. You get a condensed context; find the way out of the dead end and say exactly what to do.",
                             tools: .readOnly, whenToCall: "Only when the team is stuck after several attempts; costs money.", tier: .paid, maxSteps: 10, dailyLimit: 5),
                ProjectAgent(handle: "coder-free", role: "You are @coder-free. Make the small, well-defined code change you are given and run the tests.",
                             whenToCall: "Routine, well-defined code changes.", tier: .free, maxSteps: 30),
                ProjectAgent(handle: "coder-second", role: "You are @coder-second. Make the code change you are given, as a second pair of hands.",
                             whenToCall: "A second routine change at the same time, or another attempt.", tier: .free, maxSteps: 30),
                ProjectAgent(handle: "long-context", role: "You are @long-context. Read large amounts of code or logs and answer about them precisely.",
                             tools: .readOnly, whenToCall: "Questions that need much code or long logs read at once.", tier: .free, maxSteps: 20),
                ProjectAgent(handle: "scout", role: "You are @scout. Find where things are in the code and answer quickly and briefly.",
                             tools: .readOnly, whenToCall: "Quick lookups: where something is defined, what calls it.", tier: .free, maxSteps: 10),
            ]
        }
    }
}
