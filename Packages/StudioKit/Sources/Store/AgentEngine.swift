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

    public var isEmpty: Bool { provider.isEmpty && model.isEmpty && effort.isEmpty }

    public func routed(for task: ProjectTask, extended: AgentEngine?) -> AgentEngine {
        guard let extended, !provider.isEmpty, provider == extended.provider, !extended.model.isEmpty,
              task.title.count + task.details.count >= 2000 || Self.needsReasoning(title: task.title, details: task.details) else { return self }
        return AgentEngine(provider: provider, model: extended.model, effort: effort)
    }

    /// Prefer the configured reasoning model for investigation and design.
    /// Match phrases, not isolated words such as "test" or "error" in a log.
    public static func needsReasoning(title: String, details: String) -> Bool {
        let text = (title + " " + details.prefix(2_000)).lowercased()
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        return ["root cause", "race condition", "deadlock", "data corruption", "architecture review",
                "design a migration", "migration plan", "security review", "code review", "cross module",
                "первопричин", "причину падения", "причину зависания", "гонку данных", "гонка данных",
                "взаимоблокиров", "план миграции", "ревью кода", "ревью архитектур", "спроектируй",
                "аудит безопасности", "утечку памяти"].contains { text.contains($0) }
    }
}

/// Where an agent's engine is set, the nearest first.
public enum EngineSource: String, Codable, Hashable, Sendable, CaseIterable {
    /// This conversation only.
    case chat
    /// The project: its setting for a built-in agent, or its team's member.
    case project
    /// The agent's own, for every project.
    case agent
    /// Agents → Providers, for every agent.
    case common
}

extension AgentEngine {
    /// What an agent runs on, put together from its levels, and which level gave each part.
    public struct Resolved: Hashable, Sendable {
        /// The provider's id; empty where even Settings chose none.
        public var provider: String
        /// Empty for the provider's model from Settings.
        public var model: String
        /// Empty for the provider's effort from Settings.
        public var effort: String
        /// The level that chose the provider and model.
        public var source: EngineSource
        /// The level that chose the effort.
        public var effortSource: EngineSource
    }

    /// The ids of providers taken out of AI Studio, which older settings, projects and chats may still name.
    public static let removedProviders: Set<String> = ["ollama", "lmStudio", "gemini", "grok", "onDevice"]

    /// The provider and model come together from the nearest level that names a provider — a model alone is taken
    /// on the provider below it; the effort from the nearest that names one. Nothing named: Settings'.
    public static func resolve(_ levels: [(EngineSource, AgentEngine?)], common: AgentEngine) -> Resolved {
        // A provider AI Studio no longer has is as good as none chosen: that level lets the one below decide.
        let levels = levels.map { source, engine -> (EngineSource, AgentEngine?) in
            guard let engine, removedProviders.contains(engine.provider) else { return (source, engine) }
            return (source, AgentEngine(provider: "", model: "", effort: engine.effort))
        }
        var resolved = Resolved(provider: common.provider, model: common.model, effort: common.effort, source: .common, effortSource: .common)
        var looseModel: (String, EngineSource)?
        for (source, engine) in levels {
            guard let engine else { continue }
            if !engine.provider.isEmpty {
                resolved.provider = engine.provider
                resolved.model = engine.model.isEmpty ? (looseModel?.0 ?? "") : engine.model
                resolved.source = engine.model.isEmpty ? (looseModel?.1 ?? source) : source
                // Nearer levels were looked at first: the first provider found wins.
                looseModel = nil
                break
            }
            if !engine.model.isEmpty, looseModel == nil { looseModel = (engine.model, source) }
        }
        if let (model, source) = looseModel {
            resolved.model = model
            resolved.source = source
        }
        if let (source, engine) = levels.first(where: { !($0.1?.effort.isEmpty ?? true) }), let engine {
            resolved.effort = engine.effort
            resolved.effortSource = source
        }
        // Old project and chat overrides must stay local and drop incompatible model IDs.
        if resolved.provider == "localEngine" {
            resolved.provider = "llamaCpp"
            resolved.model = ""
        }
        return resolved
    }
}
