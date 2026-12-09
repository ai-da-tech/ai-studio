import Foundation

/// What an agent runs on, as one level of settings chooses it: a provider (an API, a subscription's program, the
/// model on this Mac), the model there and how hard it thinks. Each value left empty comes from the level below —
/// a chat's from the project's, the project's from the agent's own, the agent's from Settings.
public struct AgentEngine: Codable, Hashable, Sendable {
    /// A provider's id (`anthropic`, `claudeSubscription`…); empty inherits the provider and the model.
    public var provider: String
    /// The model on that provider; empty for the provider's model from Settings.
    public var model: String
    /// `low` … `max`; empty inherits.
    public var effort: String

    public init(provider: String = "", model: String = "", effort: String = "") {
        self.provider = provider
        self.model = model
        self.effort = effort
    }

    public var isEmpty: Bool { provider.isEmpty && effort.isEmpty }
}
