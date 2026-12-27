import AgentKit
import Foundation
import Store

/// The model servers AI Studio can talk to, and how each is set up.
public enum ProviderKind: String, Sendable, CaseIterable, Identifiable {
    case openAI, anthropic, deepSeek, openRouter, llamaCpp
    /// Subscriptions, through the vendor's own command line on this Mac.
    case claudeSubscription, chatGPTSubscription
    /// Coding agents that run as a role's engine over ACP: not models to ask, so only an agent's own engine can be one.
    case cursorAgent = "cursor", kiroAgent = "kiro", openCodeAgent = "opencode"

    public var id: Self { self }

    /// The providers Settings, the chat's helpers and any non-agent feature can use: those that answer as a model.
    public static var models: [ProviderKind] { allCases.filter { $0.acpProgram == nil } }

    /// The ACP coding agent this provider is, which acts as a role with its own tools; nil for a model's provider.
    public var acpProgram: CLIAgent? {
        switch self {
        case .cursorAgent: .cursor
        case .kiroAgent: .kiro
        case .openCodeAgent: .opencode
        default: nil
        }
    }

    /// The command-line agent a role on this provider acts through: Claude Code, Codex, Cursor, Kiro or OpenCode.
    public var program: CLIAgent? { subscription?.agent ?? acpProgram }

    /// The program's name for messages; the provider's title otherwise.
    public var programName: String { program?.name ?? title }

    /// Whether its models take pictures in a message; the others get the text read off them.
    public var seesImages: Bool {
        switch self {
        case .openAI, .anthropic, .openRouter: true
        default: false
        }
    }

    /// Product names; not translated.
    public var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .llamaCpp: "On this Mac · llama.cpp"
        case .claudeSubscription: "Claude Pro/Max · Claude Code"
        case .chatGPTSubscription: "ChatGPT Plus/Pro · Codex"
        case .cursorAgent: "Cursor"
        case .kiroAgent: "Kiro"
        case .openCodeAgent: "OpenCode"
        }
    }

    /// The cheaper model its subagents' reading jobs run on, as Claude Code's Explore runs on Haiku; nil where AI Studio
    /// knows none for sure, and they run on the agent's own. Agents → Providers → Subagents sets another.
    public var subagentModel: String? {
        switch self {
        case .anthropic: "claude-haiku-5-5"
        case .openAI: "gpt-5-mini"
        // Its chat model, without thinking: what the reasoner would think over, a subagent's search doesn't need.
        case .deepSeek: "deepseek-chat"
        // Claude Code's subagents run on the agent's model unless told: Sonnet reads and searches as well for less.
        case .claudeSubscription: "sonnet"
        default: nil
        }
    }

    /// The efforts its models may take, in its API's words, as far as AI Studio knows without the model's own
    /// list; empty where it has no such setting.
    public var efforts: [String] {
        switch self {
        case .openAI, .openRouter: ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case .anthropic, .claudeSubscription, .chatGPTSubscription: ["low", "medium", "high", "xhigh", "max"]
        // Their own thinking levels, if any, are what the program reported when a session last started.
        case .cursorAgent, .kiroAgent, .openCodeAgent:
            acpProgram.flatMap { ProgramOptionsCache.standard.latest(program: $0) }?.efforts.map(\.value) ?? []
        case .deepSeek: ["none", "low", "high", "max"]
        // gpt-oss and other thinking models on llama.cpp read reasoning_effort.
        case .llamaCpp: ["low", "medium", "high"]
        }
    }

    /// How an effort is shown: the program's own name for it, else a readable form of the value.
    public func effortName(_ value: String) -> String {
        guard let program = acpProgram, let snapshot = ProgramOptionsCache.standard.latest(program: program) else { return value }
        return snapshot.effortName(value)
    }

    /// Whether the context can be chosen here: the engines on this Mac have their own setting.
    public var offersContext: Bool { !isOnThisMac }

    /// The engines on this Mac: no key, no source to cite, the context set where they are.
    public var isOnThisMac: Bool { self == .llamaCpp }

    /// The models a coding program reported when a session last started, as a picker lists them; nil before any did.
    public func reportedModels() -> [ModelChoice]? {
        guard let program = acpProgram, let snapshot = ProgramOptionsCache.standard.latest(program: program), !snapshot.models.isEmpty else { return nil }
        return snapshot.models.map { ModelChoice(id: $0.value, name: $0.name) }
    }

    /// Local servers and subscriptions run without a key.
    public var needsKey: Bool {
        ![.llamaCpp, .claudeSubscription, .chatGPTSubscription, .cursorAgent, .kiroAgent, .openCodeAgent].contains(self)
    }

    /// The command line a subscription goes through.
    public var subscription: SubscriptionBackend.Program? {
        switch self {
        case .claudeSubscription: .claude
        case .chatGPTSubscription: .codex
        default: nil
        }
    }

}

/// How an agent runs where it is used: its provider and model, which tools it may have, how other agents see
/// it, whether it may call them, and whether each call costs money. A project's team sets these per agent;
/// elsewhere they come from Settings.
public struct AgentPolicy: Sendable {
    public var provider: ProviderKind
    public var model: String
    public var tools: ProjectAgent.Tools = .all
    /// What it does, in a line, for the agents that may call it.
    public var summary: String
    /// May call teammates with ask_agent and pass the conversation with hand_off.
    public var canConsult = true
    /// Paid per use: each call is approved, and there is a daily limit.
    public var isPaid = false
    public var dailyLimit = 0

    /// Other sessions may have used the remaining calls while approval was pending.
    @MainActor public static func recordPaidCall(key: String, limit: Int, defaults: UserDefaults = .standard) -> Bool {
        let current = defaults.integer(forKey: key)
        guard limit <= 0 || current < limit else { return false }
        defaults.set(current + 1, forKey: key)
        return true
    }

    /// Its own effort; nil for its provider's.
    public var effort: String?
    /// Which level chose the provider and model, and which the effort: the chat, the project, the agent, Settings.
    public var source = EngineSource.common
    public var effortSource = EngineSource.common

    public init(provider: ProviderKind, model: String, tools: ProjectAgent.Tools, summary: String) {
        self.provider = provider
        self.model = model
        self.tools = tools
        self.summary = summary
    }

    /// Runs on what `resolved` names: its provider (Settings' where it names none), its model or the provider's
    /// from Settings, its effort or the provider's.
    public mutating func take(_ resolved: AgentEngine.Resolved, fallback: ProviderKind, defaultModel: (ProviderKind) -> String) {
        provider = ProviderKind(rawValue: resolved.provider) ?? fallback
        model = resolved.model.isEmpty ? defaultModel(provider) : resolved.model
        // Settings' effort is per provider: left to `configure`, which takes the one of the provider run on.
        effort = resolved.effort.isEmpty || resolved.effortSource == .common || provider.efforts.isEmpty ? nil : resolved.effort
        source = resolved.source
        effortSource = resolved.effortSource
    }

    /// The same rules with this conversation's choice for the agent over them.
    public func applying(_ chat: AgentEngine?, fallback: ProviderKind, defaultModel: (ProviderKind) -> String) -> AgentPolicy {
        guard let chat, !chat.isEmpty else { return self }
        var policy = self
        let below = AgentEngine(provider: provider.rawValue, model: model, effort: effort ?? "")
        policy.take(AgentEngine.resolve([(.chat, chat), (source, below)], common: below), fallback: fallback, defaultModel: defaultModel)
        if chat.effort.isEmpty {
            policy.effort = effort
            policy.effortSource = effortSource
        }
        if chat.provider.isEmpty, chat.model.isEmpty { policy.source = source }
        return policy
    }

    /// The tools it may have of those offered.
    public func allowed(_ tools: [any Tool]) -> [any Tool] {
        switch self.tools {
        case .all: tools
        case .readOnly: ReadingShell.readOnly(tools)
        case .none: []
        }
    }
}
