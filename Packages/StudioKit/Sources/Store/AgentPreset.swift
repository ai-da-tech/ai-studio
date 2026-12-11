import Foundation

/// A whole set of engines for the built-in agents, applied in one click: strong models where thinking pays, cheap
/// ones for routine. A role's tier picks its model where the provider's line is known — Claude's, by subscription or
/// API — and its effort everywhere; elsewhere the model stays as it is.
public enum AgentPreset: String, CaseIterable, Sendable, Identifiable {
    /// The strongest model and a high effort for everyone.
    case quality
    /// Strong for writing code, planning and leading; cheap for reviewing and small jobs.
    case balanced
    /// Cheap models and low efforts, a strong model only for design.
    case economy

    public var id: String { rawValue }

    public enum Tier: Int, Sendable, Comparable {
        case cheap, medium, strong
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    /// The tier and effort a built-in role gets.
    public func plan(for role: String) -> (tier: Tier, effort: String) {
        switch (self, role) {
        case (.quality, "review"): (.strong, "medium")
        case (.quality, _): (.strong, "high")
        case (.balanced, "lead"), (.balanced, "architect"): (.strong, "high")
        case (.balanced, "dev"): (.strong, "medium")
        case (.balanced, "devops"), (.balanced, "designer"): (.medium, "medium")
        case (.balanced, _): (.cheap, "low")
        case (.economy, "architect"): (.strong, "medium")
        case (.economy, "dev"), (.economy, "designer"): (.medium, "medium")
        case (.economy, "lead"): (.medium, "low")
        case (.economy, _): (.cheap, "low")
        }
    }

    /// Models by tier on the providers whose lines are known, by provider id.
    public static let lines: [String: [Tier: String]] = [
        "claudeSubscription": [.strong: "opus", .medium: "sonnet", .cheap: "haiku"],
        "anthropic": [.strong: "claude-opus-5-5", .medium: "claude-sonnet-5-5", .cheap: "claude-haiku-5-5"],
    ]

    /// The engine a role gets on `provider`: the tier's model where the line is known, else `model`; the effort,
    /// or the nearest the provider takes, or none where it takes none.
    public func engine(for role: String, provider: String, model: String, efforts: [String]) -> AgentEngine {
        let (tier, effort) = plan(for: role)
        let chosen = Self.lines[provider]?[tier] ?? model
        return AgentEngine(provider: provider, model: chosen, effort: Self.nearest(effort, in: efforts))
    }

    /// The level itself, else the closest one the provider has; empty where it has none.
    static func nearest(_ effort: String, in efforts: [String]) -> String {
        if efforts.contains(effort) { return effort }
        let scale = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        guard let wanted = scale.firstIndex(of: effort) else { return efforts.first ?? "" }
        return efforts.min { abs((scale.firstIndex(of: $0) ?? 0) - wanted) < abs((scale.firstIndex(of: $1) ?? 0) - wanted) } ?? ""
    }
}
