import AgentKit
import Foundation

/// A setting an ACP agent offers for its session — its model, its mode, how hard it thinks — as the agent lists it
/// in `configOptions` (or, from older agents, its `modes`); the client shows it and sets it with
/// `session/set_config_option` (`session/set_mode`).
public struct AgentConfigOption: Sendable, Equatable, Identifiable, Codable {
    public struct Choice: Sendable, Equatable, Identifiable, Codable {
        public let value: String
        public let name: String
        public let description: String?
        /// The group's name, where the agent groups its choices.
        public let group: String?
        public var id: String { value }

        public init(value: String, name: String, description: String? = nil, group: String? = nil) {
            self.value = value
            self.name = name
            self.description = description
            self.group = group
        }
    }

    public let id: String
    public let name: String
    public let description: String?
    /// `model`, `mode`, `thought_level`, `model_config`, `speed`… or nil; only a hint for where to show it.
    public let category: String?
    public var currentValue: String
    public let choices: [Choice]

    /// The id of the option standing for an agent's `modes`, set with `session/set_mode`.
    public static let modesID = "_modes"
    /// The id of the option standing for an agent's `models` (older agents), set with `session/set_model`.
    public static let modelsID = "_models"

    public init(id: String, name: String, description: String? = nil, category: String?, currentValue: String, choices: [Choice]) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.currentValue = currentValue
        self.choices = choices
    }

    /// The name of the current choice.
    public var currentName: String { choices.first { $0.value == currentValue }?.name ?? currentValue }

    /// The select options of a `configOptions` list, in the agent's order; boolean ones (which this client doesn't
    /// advertise) are left out.
    public static func parse(_ list: JSONValue?) -> [AgentConfigOption] {
        (list?.arrayValue ?? []).compactMap { item in
            guard item["type"]?.stringValue == "select", let id = item["id"]?.stringValue,
                  let current = item["currentValue"]?.stringValue else { return nil }
            var choices: [Choice] = []
            for entry in item["options"]?.arrayValue ?? [] {
                if let inner = entry["options"]?.arrayValue {
                    let group = entry["name"]?.stringValue
                    choices += inner.compactMap { choice($0, group: group) }
                } else if let one = choice(entry, group: nil) {
                    choices.append(one)
                }
            }
            return AgentConfigOption(id: id, name: item["name"]?.stringValue ?? id, description: item["description"]?.stringValue,
                                     category: item["category"]?.stringValue, currentValue: current, choices: choices)
        }
    }

    /// An agent's `modes` as an option, for agents that offer modes but no config options.
    public static func modes(_ state: JSONValue?) -> AgentConfigOption? {
        guard let state, let current = state["currentModeId"]?.stringValue, let list = state["availableModes"]?.arrayValue else { return nil }
        let choices = list.compactMap { mode -> Choice? in
            guard let id = mode["id"]?.stringValue else { return nil }
            return Choice(value: id, name: mode["name"]?.stringValue ?? id, description: mode["description"]?.stringValue)
        }
        return AgentConfigOption(id: modesID, name: "Mode", category: "mode", currentValue: current, choices: choices)
    }

    /// An agent's `models` as an option, for agents that list their models there and not in config options.
    public static func models(_ state: JSONValue?) -> AgentConfigOption? {
        guard let state, let current = state["currentModelId"]?.stringValue, let list = state["availableModels"]?.arrayValue else { return nil }
        let choices = list.compactMap { model -> Choice? in
            guard let id = model["modelId"]?.stringValue ?? model["id"]?.stringValue else { return nil }
            return Choice(value: id, name: model["name"]?.stringValue ?? id, description: model["description"]?.stringValue)
        }
        return AgentConfigOption(id: modelsID, name: "Model", category: "model", currentValue: current, choices: choices)
    }

    /// What a session's start or continue answer offers: its config options, with its `modes` where they have no
    /// mode and its `models` where they have no model.
    public static func reported(_ result: JSONValue) -> [AgentConfigOption] {
        var options = parse(result["configOptions"])
        if !options.contains(where: { $0.category == "mode" }), let modes = modes(result["modes"]) { options.append(modes) }
        if !options.contains(where: { $0.category == "model" }), let models = models(result["models"]) { options.append(models) }
        return options
    }

    /// Whether this is the option that sets the mode.
    public var isMode: Bool { category == "mode" || id == Self.modesID }

    /// The choice a wanted value names: the same value, or the same name, whatever the case; nil when there is none.
    public func choice(matching wanted: String) -> Choice? {
        let wanted = wanted.lowercased()
        return choices.first { $0.value.lowercased() == wanted } ?? choices.first { $0.name.lowercased() == wanted }
    }

    /// The choice of a mode option that only plans or answers, if the agent has one.
    public static func readOnlyMode(in option: AgentConfigOption) -> String? {
        for word in ["plan", "ask", "read"] {
            if let choice = option.choices.first(where: { $0.value.lowercased().contains(word) || $0.name.lowercased().contains(word) }) {
                return choice.value
            }
        }
        return nil
    }

    /// The mode of the agent that matches what a role may do: where it may only read, the agent's plan, ask or
    /// read-only mode; else the agent's name for the role's mode. Nil when none of the agent's modes matches.
    public func modeChoice(for mode: AgentMode, readOnly: Bool) -> String? {
        if readOnly, let value = Self.readOnlyMode(in: self) { return value }
        return mode.agentNames.first { name in choices.contains { $0.value == name } }
    }

    private static func choice(_ entry: JSONValue, group: String?) -> Choice? {
        guard let value = entry["value"]?.stringValue else { return nil }
        return Choice(value: value, name: entry["name"]?.stringValue ?? value, description: entry["description"]?.stringValue, group: group)
    }
}
