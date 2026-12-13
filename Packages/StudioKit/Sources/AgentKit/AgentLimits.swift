import Foundation

/// How long an agent works on its own and how much it may write in one answer: Settings' values for every agent,
/// and an agent's own where it has them.
public struct AgentLimits: Sendable, Equatable, Codable {
    /// Model turns in a run before AI Studio pauses it; asked to go on, the agent picks up where it stopped.
    public static let defaultSteps = 150
    public static let defaultTokens = 32_000
    public static let stepRange = 5...500
    /// What a run may be given per answer; a model that writes less stops sooner on its own.
    public static let tokenChoices = [4_000, 8_000, 16_000, 32_000, 64_000, 128_000]

    public var steps: Int
    public var tokens: Int
    /// An agent's own values, by its handle.
    public var ownSteps: [String: Int]
    public var ownTokens: [String: Int]

    public init(steps: Int = defaultSteps, tokens: Int = defaultTokens, ownSteps: [String: Int] = [:], ownTokens: [String: Int] = [:]) {
        self.steps = steps
        self.tokens = tokens
        self.ownSteps = ownSteps
        self.ownTokens = ownTokens
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        steps = try container.decodeIfPresent(Int.self, forKey: .steps) ?? Self.defaultSteps
        tokens = try container.decodeIfPresent(Int.self, forKey: .tokens) ?? Self.defaultTokens
        ownSteps = try container.decodeIfPresent([String: Int].self, forKey: .ownSteps) ?? [:]
        ownTokens = try container.decodeIfPresent([String: Int].self, forKey: .ownTokens) ?? [:]
    }

    public func steps(for agent: String) -> Int {
        min(max(ownSteps[agent] ?? steps, Self.stepRange.lowerBound), Self.stepRange.upperBound)
    }

    public func tokens(for agent: String) -> Int { max(ownTokens[agent] ?? tokens, 1_000) }

    /// The profile with the limits it runs under.
    public func apply(to profile: inout AgentProfile) {
        profile.maxSteps = steps(for: profile.id)
        profile.maxTokens = tokens(for: profile.id)
    }
}
