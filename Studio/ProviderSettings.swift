import AgentClients
import AgentKit
import Environments
import Foundation
import Observation
import LocalInference
import Providers
import Store

/// The model servers AI Studio can talk to, and how each is set up.
enum ProviderKind: String, CaseIterable, Identifiable {
    case openAI, anthropic, deepSeek, openRouter, llamaCpp, ollama, lmStudio
    /// Subscriptions, through the vendor's own command line on this Mac.
    case claudeSubscription, chatGPTSubscription
    /// Coding agents that run as a role's engine over ACP: not models to ask, so only an agent's own engine can be one.
    case cursorAgent = "cursor", kiroAgent = "kiro", openCodeAgent = "opencode"

    var id: Self { self }

    /// The providers Settings, the chat's helpers and any non-agent feature can use: those that answer as a model.
    static var models: [ProviderKind] { allCases.filter { $0.acpProgram == nil } }

    /// The ACP coding agent this provider is, which acts as a role with its own tools; nil for a model's provider.
    var acpProgram: CLIAgent? {
        switch self {
        case .cursorAgent: .cursor
        case .kiroAgent: .kiro
        case .openCodeAgent: .opencode
        default: nil
        }
    }

    /// The command-line agent a role on this provider acts through: Claude Code, Codex, Cursor, Kiro or OpenCode.
    var program: CLIAgent? { subscription?.agent ?? acpProgram }

    /// The program's name for messages; the provider's title otherwise.
    var programName: String { program?.name ?? title }

    /// Whether its models take pictures in a message; the others get the text read off them.
    var seesImages: Bool {
        switch self {
        case .openAI, .anthropic, .openRouter: true
        default: false
        }
    }

    /// Product names; not translated.
    var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .llamaCpp: "On this Mac · llama.cpp"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .claudeSubscription: "Claude Pro/Max · Claude Code"
        case .chatGPTSubscription: "ChatGPT Plus/Pro · Codex"
        case .cursorAgent: "Cursor"
        case .kiroAgent: "Kiro"
        case .openCodeAgent: "OpenCode"
        }
    }

    /// A starting point; the user can type any model the server has.
    var defaultModel: String {
        switch self {
        case .openAI: "gpt-5"
        case .anthropic: AnthropicBackend.defaultModel
        case .deepSeek: "deepseek-chat"
        case .openRouter: "anthropic/claude-opus-5-5"
        case .llamaCpp: EngineSettings.suggestedGGUF[0]
        case .ollama: "llama3.1"
        case .lmStudio: "local-model"
        case .claudeSubscription, .chatGPTSubscription, .cursorAgent, .kiroAgent, .openCodeAgent: SubscriptionBackend.defaultModel
        }
    }

    /// The cheaper model its subagents' reading jobs run on, as Claude Code's Explore runs on Haiku; nil where AI Studio
    /// knows none for sure, and they run on the agent's own. Agents → Providers → Subagents sets another.
    var subagentModel: String? {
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
    var efforts: [String] {
        switch self {
        case .openAI, .openRouter: ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case .anthropic, .claudeSubscription, .chatGPTSubscription: ["low", "medium", "high", "xhigh", "max"]
        // Their own thinking levels, if any, are what the program reported when a session last started.
        case .cursorAgent, .kiroAgent, .openCodeAgent:
            acpProgram.flatMap { ProgramOptionsCache.standard.latest(program: $0) }?.efforts.map(\.value) ?? []
        case .deepSeek: ["none", "low", "high", "max"]
        case .ollama, .lmStudio: ["none", "low", "medium", "high"]
        // gpt-oss and other thinking models on llama.cpp read reasoning_effort.
        case .llamaCpp: ["low", "medium", "high"]
        }
    }

    /// How an effort is shown: the program's own name for it, else a readable form of the value.
    func effortName(_ value: String) -> String {
        guard let program = acpProgram, let snapshot = ProgramOptionsCache.standard.latest(program: program) else { return value }
        return snapshot.effortName(value)
    }

    /// Whether the context can be chosen here: the engines on this Mac have their own setting.
    var offersContext: Bool { !isOnThisMac }

    /// The engines on this Mac: no key, no source to cite, the context set where they are.
    var isOnThisMac: Bool { self == .llamaCpp }

    /// The windows to offer, in tokens, for a model whose own window (and largest, for Codex) is known or not.
    func contexts(for model: ModelChoice?) -> [Int] {
        // A window set by hand for the model counts as its own.
        var model = model
        if let id = model?.id, let manual = ModelWindows().window(for: id) { model?.context = manual }
        switch self {
        case .claudeSubscription:
            return [SubscriptionBackend.millionTokens]
        case .chatGPTSubscription:
            let most = model?.maxContext ?? model?.context ?? 872_000
            return [128_000, 272_000, 500_000, 872_000].filter { $0 <= most }
        default:
            let most = model?.context ?? .max
            return [32_000, 64_000, 128_000, 200_000, 400_000, 1_000_000].filter { $0 < most }
        }
    }

    /// The models it has, from its own list: nil where there is none to ask.
    func models(apiKey: String?) async throws -> [ModelChoice]? {
        switch self {
        case .anthropic: try await ModelCatalog.anthropicModels(apiKey: apiKey ?? "")
        case .openAI: try await ModelCatalog.models(on: .openAI, apiKey: apiKey)
        case .deepSeek: try await ModelCatalog.models(on: .deepSeek, apiKey: apiKey)
        case .openRouter: try await ModelCatalog.models(on: .openRouter, apiKey: apiKey)
        case .ollama: try await ModelCatalog.models(on: .ollama, apiKey: nil)
        case .lmStudio: try await ModelCatalog.models(on: .lmStudio, apiKey: nil)
        case .claudeSubscription: await SubscriptionBackend.models(.claude)
        case .chatGPTSubscription: await SubscriptionBackend.models(.codex)
        // The program lists its models itself when it starts: those its last session reported.
        case .cursorAgent, .kiroAgent, .openCodeAgent: reportedModels()
        case .llamaCpp: EngineSettings.suggestedGGUF.map { ModelChoice(id: $0) }
        }
    }

    /// The models a coding program reported when a session last started, as a picker lists them; nil before any did.
    func reportedModels() -> [ModelChoice]? {
        guard let program = acpProgram, let snapshot = ProgramOptionsCache.standard.latest(program: program), !snapshot.models.isEmpty else { return nil }
        return snapshot.models.map { ModelChoice(id: $0.value, name: $0.name) }
    }

    /// Local servers and subscriptions run without a key.
    var needsKey: Bool {
        ![.llamaCpp, .ollama, .lmStudio, .claudeSubscription, .chatGPTSubscription, .cursorAgent, .kiroAgent, .openCodeAgent].contains(self)
    }

    /// The command line a subscription goes through.
    var subscription: SubscriptionBackend.Program? {
        switch self {
        case .claudeSubscription: .claude
        case .chatGPTSubscription: .codex
        default: nil
        }
    }

    var keychain: KeychainSecret {
        KeychainSecret(account: "api-key.\(rawValue)")
    }

    /// Has a key, or needs none — as a view asks: never waits on the keychain, and takes a key as there until the
    /// secrets are read at launch (see `SecretPresence`).
    @MainActor var isReady: Bool {
        !needsKey || keychain.isSavedForView != false
    }

    func backend(apiKey: String?) -> any ModelBackend {
        switch self {
        case .anthropic: AnthropicBackend(apiKey: apiKey ?? "")
        case .openAI: OpenAIResponsesBackend(apiKey: apiKey)
        case .deepSeek: OpenAICompatibleBackend(server: .deepSeek, apiKey: apiKey)
        case .openRouter: OpenAICompatibleBackend(server: .openRouter, apiKey: apiKey)
        case .llamaCpp: LocalEngineBackend(contextLength: LocalEngineOptions.llamaContext)
        case .ollama: OpenAICompatibleBackend(server: .ollama)
        case .lmStudio: OpenAICompatibleBackend(server: .lmStudio)
        case .claudeSubscription: SubscriptionBackend(.claude)
        case .chatGPTSubscription: SubscriptionBackend(.codex)
        case .cursorAgent, .kiroAgent, .openCodeAgent: ProgramOnlyBackend(name: title)
        }
    }
}

/// Which provider and model the default agent uses. The choice lives in user defaults, keys in the keychain.
enum ProviderSettings {
    static let providerKey = "provider"

    static func migrateLocalPreferences(_ defaults: UserDefaults = .standard) {
        EngineSettings.migratePreferences(in: defaults, providerKey: providerKey,
                                          inlineProviderKey: InlineSuggestions.providerKey,
                                          inlineModelKey: InlineSuggestions.modelKey,
                                          provider: ProviderKind.llamaCpp.rawValue)
    }

    static var provider: ProviderKind {
        // A coding agent's program isn't a model to ask: left from an agent's engine, it falls back to the default.
        get { UserDefaults.standard.string(forKey: providerKey).flatMap(ProviderKind.init).flatMap { $0.acpProgram == nil ? $0 : nil } ?? .openAI }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: providerKey) }
    }

    static func modelKey(for provider: ProviderKind) -> String {
        "model.\(provider.rawValue)"
    }

    static func model(for provider: ProviderKind) -> String {
        let stored = UserDefaults.standard.string(forKey: modelKey(for: provider)) ?? ""
        return stored.isEmpty ? provider.defaultModel : stored
    }

    static func subagentModelKey(for provider: ProviderKind) -> String { "subagentModel.\(provider.rawValue)" }

    /// The model subagents' reading jobs run on at this provider: the one set in Settings, else its cheaper model;
    /// nil runs them on the agent's own.
    static func subagentModel(for provider: ProviderKind) -> String? {
        let stored = UserDefaults.standard.string(forKey: subagentModelKey(for: provider))?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? provider.subagentModel : stored
    }

    /// The agent's profile on its provider's subagent model, with the least effort the provider takes; nil when it
    /// has none or it is the agent's own model at the same effort.
    static func subagentProfile(_ profile: AgentProfile, provider: ProviderKind) -> AgentProfile? {
        guard let model = subagentModel(for: provider) else { return nil }
        var fast = profile
        fast.model = model
        fast.effort = provider == .openAI ? OpenAIResponsesBackend.leastEffort(for: model)
            : ["none", "minimal", "low"].first { provider.efforts.contains($0) }
        return fast.model == profile.model && fast.effort == profile.effort ? nil : fast
    }

    /// The subagents' cheaper model also sums a long conversation up, where Settings has one for the provider:
    /// the summary is reading work, as their jobs are.
    static func summarizing(_ profile: inout AgentProfile, provider: ProviderKind) async {
        guard let fast = subagentProfile(profile, provider: provider), fast.model != profile.model else { return }
        profile.summaryModel = fast.model
        profile.summaryEffort = fast.effort
        profile.summaryWindow = await window(for: provider, model: fast.model)
    }

    // MARK: Effort and context

    static func effortKey(for provider: ProviderKind) -> String { "effort.\(provider.rawValue)" }
    /// Claude Code's Ultracode, per agent, set on its card where it runs on Claude Code: on, Claude plans a workflow
    /// of many subagents for each substantive task. One switch for every agent on Providers was hard to find and
    /// belonged with the agent (the user, 2026-12-14).
    static func ultracodeKey(_ agentID: String) -> String { "ultracode.\(agentID)" }
    static func ultracode(for agentID: String) -> Bool { UserDefaults.standard.bool(forKey: ultracodeKey(agentID)) }
    /// Where agents on Claude Code sum their conversation up, in tokens; 0 leaves Claude Code's own (about 400K on
    /// its 1M models). Each step reads the whole conversation again: a task of 150 steps grown to 300K read some 27M
    /// tokens (the user, 2026-12-14), so it is 200K unless chosen.
    /// One setting with the agents AI Studio runs itself (`AgentProfile.defaultBudget`), on Providers → Every agent.
    static var compactWindow: Int? {
        let chosen = UserDefaults.standard.object(forKey: AgentProfile.budgetKey) as? Int ?? AgentProfile.standardBudget
        return chosen >= ClaudeCodeSession.minimumCompactWindow ? chosen : nil
    }
    /// A Claude Code session whose conversation ended a turn above this many tokens isn't taken up again for the
    /// next one: a new session starts with the task's history in its first message. Going on, every step of the
    /// next turn read the whole of it again — review fixes began at 100K (the user, 2026-12-14). 0 always goes on.
    /// Each coding agent has its own: `freshSession.<agent>` and `turnBudget.<agent>`. The global values of before
    /// (`claude.freshSessionAbove`, `claude.turnBudget`) belong to Claude Code and are copied to its keys once.
    static let legacyFreshSessionKey = "claude.freshSessionAbove"
    static let legacyTurnBudgetKey = "claude.turnBudget"
    static let defaultFreshSession = 120_000
    static let defaultTurnBudget = 10_000_000
    static func freshSessionKey(for agentID: String) -> String { "freshSession.\(agentID)" }
    static func turnBudgetKey(for agentID: String) -> String { "turnBudget.\(agentID)" }

    /// Copies the old global values into Claude Code's keys, once; the other agents stay at their defaults.
    static func migrateTokenSettings(_ defaults: UserDefaults = .standard) {
        for (legacy, key) in [(legacyFreshSessionKey, freshSessionKey(for: "claude")), (legacyTurnBudgetKey, turnBudgetKey(for: "claude"))] {
            if defaults.object(forKey: key) == nil, let old = defaults.object(forKey: legacy) as? Int { defaults.set(old, forKey: key) }
        }
    }

    static func freshSession(for agentID: String) -> Int {
        migrateTokenSettings()
        return UserDefaults.standard.object(forKey: freshSessionKey(for: agentID)) as? Int ?? defaultFreshSession
    }
    static func turnBudget(for agentID: String) -> Int {
        migrateTokenSettings()
        return UserDefaults.standard.object(forKey: turnBudgetKey(for: agentID)) as? Int ?? defaultTurnBudget
    }
    static func contextKey(for provider: ProviderKind) -> String { "context.\(provider.rawValue)" }

    /// The effort chosen for the provider's models; nil leaves each model's default.
    static func effort(for provider: ProviderKind) -> String? {
        let stored = UserDefaults.standard.string(forKey: effortKey(for: provider)) ?? ""
        return stored.isEmpty || provider.efforts.isEmpty ? nil : stored
    }

    /// The context chosen, in tokens; nil gives the model its whole window.
    static func context(for provider: ProviderKind) -> Int? {
        let stored = UserDefaults.standard.integer(forKey: contextKey(for: provider))
        return stored > 0 && provider.offersContext ? stored : nil
    }

    /// The profile set to run on `provider` and `model` with the effort and context chosen for that provider. The
    /// model's window comes with `window(for:model:)`, so a long conversation is summed up before it outgrows it.
    /// `effort` is an agent's own, which wins over the provider's.
    static func configure(_ profile: inout AgentProfile, provider: ProviderKind, model: String, effort own: String? = nil) {
        profile.model = model
        if let own, !own.isEmpty, !provider.efforts.isEmpty { profile.effort = own } else { profile.effort = effort(for: provider) }
        profile.context = context(for: provider)
        AgentLimits.saved.apply(to: &profile)
    }

    // MARK: Models' windows

    static func windowsKey(for provider: ProviderKind) -> String { "windows.\(provider.rawValue)" }

    /// Keeps what a provider's list said of its models' windows, for runs to come.
    static func remember(_ models: [ModelChoice], of provider: ProviderKind) {
        let windows = Dictionary(models.compactMap { model in model.context.map { (model.id, $0) } }, uniquingKeysWith: { first, _ in first })
        UserDefaults.standard.set(windows, forKey: windowsKey(for: provider))
    }

    /// The window the provider's list gave for the model, as kept; nil when its list hasn't said.
    static func reportedWindow(for provider: ProviderKind, model: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: windowsKey(for: provider)) as? [String: Int])?[model]
    }

    /// Providers whose list was asked for since AI Studio started: once each, as it may be slow or unreachable.
    @MainActor private static var asked: Set<ProviderKind> = []

    /// A model's context window: the one set by hand for its id in Agents → Providers, else from its provider's
    /// list, kept from Settings or asked for once; nil when unknown. The engines on this Mac run with the context
    /// set for them, which a window set by hand doesn't change.
    @MainActor
    static func window(for provider: ProviderKind, model: String) async -> Int? {
        switch provider {
        case .llamaCpp: return LocalEngineOptions.llamaContext ?? EngineSettings.llamaDefaultContext
        default: break
        }
        if let manual = ModelWindows().window(for: model) { return manual }
        // Claude Code's own window unless 1M is chosen, which then is the context.
        if provider == .claudeSubscription { return 200_000 }
        func known() -> Int? {
            (UserDefaults.standard.dictionary(forKey: windowsKey(for: provider)) as? [String: Int])?[model]
        }
        if let window = known() { return window }
        guard !asked.contains(provider) else { return nil }
        asked.insert(provider)
        let key = provider.needsKey ? ((try? provider.keychain.read()) ?? nil) : nil
        guard let models = try? await provider.models(apiKey: key) else { return nil }
        remember(models, of: provider)
        return known()
    }

    // MARK: Per agent

    /// An agent's own provider; none means it uses the one chosen for all.
    static func agentProviderKey(_ agentID: String) -> String { "agent.\(agentID).provider" }
    /// An agent's own model on its provider; empty means that provider's model from the Model tab.
    static func agentModelKey(_ agentID: String) -> String { "agent.\(agentID).model" }
    /// An agent's own effort; empty means its provider's.
    static func agentEffortKey(_ agentID: String) -> String { "agent.\(agentID).effort" }

    /// The agent's own engine, as its card and the chat's "Everywhere" set it; a model counts only with a provider.
    static func agentEngine(_ agentID: String) -> AgentEngine {
        let defaults = UserDefaults.standard
        let provider = ownProvider(for: agentID)?.rawValue ?? ""
        return AgentEngine(provider: provider,
                           model: provider.isEmpty ? "" : (defaults.string(forKey: agentModelKey(agentID)) ?? "").trimmingCharacters(in: .whitespaces),
                           effort: defaults.string(forKey: agentEffortKey(agentID)) ?? "")
    }

    /// Settings' provider, its model and effort.
    static var commonEngine: AgentEngine {
        let provider = self.provider
        return AgentEngine(provider: provider.rawValue, model: model(for: provider), effort: effort(for: provider) ?? "")
    }

    static func ownProvider(for agentID: String) -> ProviderKind? {
        UserDefaults.standard.string(forKey: agentProviderKey(agentID)).flatMap(ProviderKind.init)
    }

    /// The provider and model an agent works with: its own when set, else the ones chosen for all —
    /// so the reviewer can run on a cheaper model than the one who codes.
    static func choice(for agentID: String) -> (provider: ProviderKind, model: String) {
        guard let own = ownProvider(for: agentID) else { return (provider, model(for: provider)) }
        let stored = (UserDefaults.standard.string(forKey: agentModelKey(agentID)) ?? "").trimmingCharacters(in: .whitespaces)
        return (own, stored.isEmpty ? model(for: own) : stored)
    }
}

/// Tools the user allowed for a whole agent. Kept in user defaults until the Store module holds settings.
enum AgentGrants {
    private static func key(_ agentID: String) -> String { "grants.\(agentID)" }

    static func tools(for agentID: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key(agentID)) ?? [])
    }

    static func allow(_ tool: String, for agentID: String) {
        UserDefaults.standard.set(Array(tools(for: agentID).union([tool])).sorted(), forKey: key(agentID))
    }

    static func revoke(_ tool: String, for agentID: String) {
        UserDefaults.standard.set(Array(tools(for: agentID).subtracting([tool])).sorted(), forKey: key(agentID))
    }
}

/// How an agent runs where it is used: its provider and model, which tools it may have, how other agents see
/// it, whether it may call them, and whether each call costs money. A project's team sets these per agent;
/// elsewhere they come from Settings.
struct AgentPolicy {
    var provider: ProviderKind
    var model: String
    var tools: ProjectAgent.Tools = .all
    /// What it does, in a line, for the agents that may call it.
    var summary: String
    /// May call teammates with ask_agent and pass the conversation with hand_off.
    var canConsult = true
    /// Paid per use: each call is approved, and there is a daily limit.
    var isPaid = false
    var dailyLimit = 0
    /// Its own effort; nil for its provider's.
    var effort: String?
    /// Which level chose the provider and model, and which the effort: the chat, the project, the agent, Settings.
    var source = EngineSource.common
    var effortSource = EngineSource.common

    static func standardTools(for handle: String) -> ProjectAgent.Tools {
        ["architect", "review"].contains(handle) || CustomAgents.readsOnly(handle) ? .readOnly : .all
    }

    /// A built-in agent's rules, its engine from the project's setting for it, else its own, else Settings'.
    static func standard(_ agent: AgentProfile, project: AgentEngine? = nil) -> AgentPolicy {
        // @architect and @review only read: every reading tool, its project's MCP servers' included, and nothing that changes.
        var policy = AgentPolicy(provider: ProviderSettings.provider, model: "", tools: standardTools(for: agent.id), summary: AgentsSection.modelSummary(agent.id))
        policy.take(AgentEngine.resolve([(.project, project), (.agent, ProviderSettings.agentEngine(agent.id))], common: ProviderSettings.commonEngine))
        return policy
    }

    /// Runs on what `resolved` names: its provider (Settings' where it names none), its model or the provider's
    /// from Settings, its effort or the provider's.
    mutating func take(_ resolved: AgentEngine.Resolved) {
        provider = ProviderKind(rawValue: resolved.provider) ?? ProviderSettings.provider
        model = resolved.model.isEmpty ? ProviderSettings.model(for: provider) : resolved.model
        // Settings' effort is per provider: left to `configure`, which takes the one of the provider run on.
        effort = resolved.effort.isEmpty || resolved.effortSource == .common || provider.efforts.isEmpty ? nil : resolved.effort
        source = resolved.source
        effortSource = resolved.effortSource
    }

    /// The same rules with this conversation's choice for the agent over them.
    func applying(_ chat: AgentEngine?) -> AgentPolicy {
        guard let chat, !chat.isEmpty else { return self }
        var policy = self
        let below = AgentEngine(provider: provider.rawValue, model: model, effort: effort ?? "")
        policy.take(AgentEngine.resolve([(.chat, chat), (source, below)], common: below))
        if chat.effort.isEmpty {
            policy.effort = effort
            policy.effortSource = effortSource
        }
        if chat.provider.isEmpty, chat.model.isEmpty { policy.source = source }
        return policy
    }

    /// The tools it may have of those offered.
    func allowed(_ tools: [any Tool]) -> [any Tool] {
        switch self.tools {
        case .all: tools
        case .readOnly: ReadingShell.readOnly(tools)
        case .none: []
        }
    }
}

/// Each provider's models, as its own list gives them: asked for once a run, so the chat's menu can offer them.
@MainActor
@Observable
final class ProviderModels {
    static let shared = ProviderModels()

    private(set) var lists: [ProviderKind: [ModelChoice]] = [:]
    private var asked: Set<ProviderKind> = []

    /// A Claude subscription runs Claude's models: with an Anthropic key, every one the API lists, older versions too.
    func models(of kind: ProviderKind) -> [ModelChoice] {
        let list = lists[kind] ?? []
        guard kind == .claudeSubscription else { return list }
        let known = Set(list.map(\.id))
        return list + (lists[.anthropic] ?? []).filter { $0.id.hasPrefix("claude-") && !known.contains($0.id) }
    }

    /// What a coding program's session reported, kept for the pickers of Setup; the list and efforts follow it at once.
    func record(_ options: [AgentConfigOption], program: CLIAgent, host: String) {
        ProgramOptionsCache.standard.record(options, program: program, host: host)
        guard let kind = ProviderKind.allCases.first(where: { $0.acpProgram == program }), let list = kind.reportedModels() else { return }
        lists[kind] = list
    }

    /// A list read elsewhere, such as in Settings.
    func keep(_ list: [ModelChoice], of kind: ProviderKind) { lists[kind] = list }

    /// Asks the providers not asked yet; the key is read off the main thread, and an unreachable one leaves no list.
    func load(_ kinds: [ProviderKind]) {
        // The subscription's list grows by the API's when there is a key for it.
        let kinds = kinds.contains(.claudeSubscription) && ProviderKind.anthropic.keychain.isSavedForView == true ? kinds + [.anthropic] : kinds
        for kind in kinds where !asked.contains(kind) {
            asked.insert(kind)
            Task {
                let list = await Task.detached {
                    let key = kind.needsKey ? ((try? kind.keychain.read()) ?? nil) : nil
                    return try? await kind.models(apiKey: key)
                }.value
                guard let list, !list.isEmpty else { return }
                ProviderSettings.remember(list, of: kind)
                lists[kind] = list
            }
        }
    }
}


/// What a coding agent's provider gives where a model is asked directly: nothing, with the reason.
struct ProgramOnlyBackend: ModelBackend {
    let name: String

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: HostFailure("\(name) works as an agent with tools in a project; choose a model's provider for this.")) }
    }
}
