import AgentKit
import Foundation
import Providers

/// The model servers AI Studio can talk to, and how each is set up.
enum ProviderKind: String, CaseIterable, Identifiable {
    case openAI, anthropic, deepSeek, openRouter, ollama, lmStudio, onDevice

    var id: Self { self }

    /// Product names; not translated.
    var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .onDevice: "Apple (on this Mac)"
        }
    }

    /// A starting point; the user can type any model the server has.
    var defaultModel: String {
        switch self {
        case .openAI: "gpt-5"
        case .anthropic: AnthropicBackend.defaultModel
        case .deepSeek: "deepseek-chat"
        case .openRouter: "anthropic/claude-opus-5-5"
        case .ollama: "llama3.1"
        case .lmStudio: "local-model"
        case .onDevice: "apple-on-device"
        }
    }

    /// Local servers run without a key.
    var needsKey: Bool {
        self != .ollama && self != .lmStudio && self != .onDevice
    }

    var keychain: KeychainSecret {
        KeychainSecret(account: "api-key.\(rawValue)")
    }

    func backend(apiKey: String?) -> any ModelBackend {
        switch self {
        case .anthropic: AnthropicBackend(apiKey: apiKey ?? "")
        case .openAI: OpenAICompatibleBackend(server: .openAI, apiKey: apiKey)
        case .deepSeek: OpenAICompatibleBackend(server: .deepSeek, apiKey: apiKey)
        case .openRouter: OpenAICompatibleBackend(server: .openRouter, apiKey: apiKey)
        case .ollama: OpenAICompatibleBackend(server: .ollama)
        case .lmStudio: OpenAICompatibleBackend(server: .lmStudio)
        case .onDevice: FoundationModelsBackend()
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
