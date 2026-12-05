import AgentClients
import AgentKit
import Foundation
import LocalInference
import Providers
import Store

/// The model servers AI Studio can talk to, and how each is set up.
enum ProviderKind: String, CaseIterable, Identifiable {
    case openAI, anthropic, gemini, grok, deepSeek, openRouter, localEngine, ollama, lmStudio, onDevice
    /// Subscriptions, through the vendor's own command line on this Mac.
    case claudeSubscription, chatGPTSubscription

    var id: Self { self }

    /// Product names; not translated.
    var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        case .grok: "xAI Grok"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .localEngine: "On this Mac · mistral.rs"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .onDevice: "Apple (on this Mac)"
        case .claudeSubscription: "Claude Pro/Max · Claude Code"
        case .chatGPTSubscription: "ChatGPT Plus/Pro · Codex"
        }
    }

    /// A starting point; the user can type any model the server has.
    var defaultModel: String {
        switch self {
        case .openAI: "gpt-5"
        case .anthropic: AnthropicBackend.defaultModel
        case .gemini: "gemini-flash-latest"
        case .grok: "grok-4.7"
        case .deepSeek: "deepseek-chat"
        case .openRouter: "anthropic/claude-opus-5-5"
        case .localEngine: EngineSettings.suggestedModels[0]
        case .ollama: "llama3.1"
        case .lmStudio: "local-model"
        case .onDevice: "apple-on-device"
        case .claudeSubscription, .chatGPTSubscription: SubscriptionBackend.defaultModel
        }
    }

    /// Local servers and subscriptions run without a key.
    var needsKey: Bool {
        ![.localEngine, .ollama, .lmStudio, .onDevice, .claudeSubscription, .chatGPTSubscription].contains(self)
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

    /// Has a key, or needs none.
    var isReady: Bool {
        !needsKey || ((try? keychain.read()) ?? nil)?.isEmpty == false
    }

    func backend(apiKey: String?) -> any ModelBackend {
        switch self {
        case .anthropic: AnthropicBackend(apiKey: apiKey ?? "")
        case .openAI: OpenAICompatibleBackend(server: .openAI, apiKey: apiKey)
        case .gemini: OpenAICompatibleBackend(server: .gemini, apiKey: apiKey)
        case .grok: OpenAICompatibleBackend(server: .xAI, apiKey: apiKey)
        case .deepSeek: OpenAICompatibleBackend(server: .deepSeek, apiKey: apiKey)
        case .openRouter: OpenAICompatibleBackend(server: .openRouter, apiKey: apiKey)
        case .localEngine: LocalEngineBackend(quantization: LocalEngineOptions.quantization, contextLength: LocalEngineOptions.contextLength)
        case .ollama: OpenAICompatibleBackend(server: .ollama)
        case .lmStudio: OpenAICompatibleBackend(server: .lmStudio)
        case .onDevice: FoundationModelsBackend()
        case .claudeSubscription: SubscriptionBackend(.claude)
        case .chatGPTSubscription: SubscriptionBackend(.codex)
        }
    }
}

/// Which provider and model the default agent uses. The choice lives in user defaults, keys in the keychain.
enum ProviderSettings {
    static let providerKey = "provider"

    static var provider: ProviderKind {
        get { UserDefaults.standard.string(forKey: providerKey).flatMap(ProviderKind.init) ?? .openAI }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: providerKey) }
    }

    static func modelKey(for provider: ProviderKind) -> String {
        "model.\(provider.rawValue)"
    }

    static func model(for provider: ProviderKind) -> String {
        let stored = UserDefaults.standard.string(forKey: modelKey(for: provider)) ?? ""
        return stored.isEmpty ? provider.defaultModel : stored
    }

    // MARK: Per agent

    /// An agent's own provider; none means it uses the one chosen for all.
    static func agentProviderKey(_ agentID: String) -> String { "agent.\(agentID).provider" }
    /// An agent's own model on its provider; empty means that provider's model from the Model tab.
    static func agentModelKey(_ agentID: String) -> String { "agent.\(agentID).model" }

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

    static func standard(_ agent: AgentProfile) -> AgentPolicy {
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        // @architect only reads: every reading tool, its project's MCP servers' included, and nothing that changes.
        return AgentPolicy(provider: provider, model: model, tools: agent.id == "architect" ? .readOnly : .all, summary: AgentsSection.modelSummary(agent.id))
    }

    /// The tools it may have of those offered.
    func allowed(_ tools: [any Tool]) -> [any Tool] {
        switch self.tools {
        case .all: tools
        case .readOnly: tools.filter { $0.spec.risk == .read && !$0.spec.alwaysAsks }
        case .none: []
        }
    }
}
