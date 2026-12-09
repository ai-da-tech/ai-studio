import AgentKit
import Foundation

/// A setting an ACP agent offers for its session — its model, its mode, how hard it thinks — as the agent lists it
/// in `configOptions` (or, from older agents, its `modes`); the client shows it and sets it with
/// `session/set_config_option` (`session/set_mode`).
public struct AgentConfigOption: Sendable, Equatable, Identifiable {
    public struct Choice: Sendable, Equatable, Identifiable {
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

    private static func choice(_ entry: JSONValue, group: String?) -> Choice? {
        guard let value = entry["value"]?.stringValue else { return nil }
        return Choice(value: value, name: entry["name"]?.stringValue ?? value, description: entry["description"]?.stringValue, group: group)
    }
}
