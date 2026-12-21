import AgentKit
import Foundation
import Observation
import Store

/// An agent the user made on the Agents page: a handle, what it does, its instructions and whether it only reads. It
/// runs as the built-in ones do — on the engine set for it, else Settings' — and joins chats at once and projects
/// that tick it in Edit Project → Agents.
struct CustomAgent: Codable, Hashable, Identifiable {
    var id: String
    var summary: String
    var instructions: String
    var instructionFiles: [InstructionFile]?
    var readOnly: Bool
    var maxSteps: Int

    init(id: String = "", summary: String = "", instructions: String = "", readOnly: Bool = false, maxSteps: Int = AgentLimits.defaultSteps) {
        self.id = id
        self.summary = summary
        self.instructions = instructions
        self.readOnly = readOnly
        self.maxSteps = maxSteps
    }

    /// As a model is given it: who it is, the user's instructions, and the rules every built-in agent works by.
    var profile: AgentProfile {
        AgentProfile(id: id, displayName: id, systemPrompt: "You are @\(id). \(InstructionFile.combined(instructions, files: instructionFiles ?? []))\n\n\(AgentProfile.workingRules)",
                     model: "", maxSteps: maxSteps, maxTokens: AgentLimits.defaultTokens)
    }
}

/// The user's own agents, kept in AI Studio's settings.
@MainActor
@Observable
final class CustomAgents {
    static let shared = CustomAgents()
    nonisolated static let key = "CustomAgents"

    private(set) var agents: [CustomAgent]

    private init() { agents = Self.read() }

    nonisolated private static func read() -> [CustomAgent] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([CustomAgent].self, from: $0) } ?? []
    }

    var profiles: [AgentProfile] { agents.map(\.profile) }

    func agent(_ id: String) -> CustomAgent? { agents.first { $0.id == id } }

    /// Adds `agent`, or puts it in the place of the one called `original`.
    func save(_ agent: CustomAgent, replacing original: String?) {
        if let original, let index = agents.firstIndex(where: { $0.id == original }) {
            agents[index] = agent
        } else {
            agents.append(agent)
        }
        write()
    }

    func remove(_ id: String) {
        agents.removeAll { $0.id == id }
        write()
    }

    private func write() {
        UserDefaults.standard.set(try? JSONEncoder().encode(agents), forKey: Self.key)
    }

    /// Whether a made agent only reads: read where the agent's rules are made, off the main actor too.
    nonisolated static func readsOnly(_ id: String) -> Bool { read().first { $0.id == id }?.readOnly ?? false }

    /// What a made agent does, in its maker's words; "" for any other.
    nonisolated static func summary(_ id: String) -> String { read().first { $0.id == id }?.summary ?? "" }

    /// Why `handle` can't name a new agent, or nil: a word of small letters, digits and dashes no other agent has.
    func problem(with handle: String, original: String?) -> String? {
        if handle.isEmpty { return String(localized: "Name the agent.") }
        if !handle.allSatisfy({ ($0.isLetter && $0.isLowercase) || $0.isNumber || $0 == "-" }) || !(handle.first?.isLetter ?? false) {
            return String(localized: "A handle is small letters, digits and dashes, starting with a letter.")
        }
        let taken = Set(AgentProfile.builtIn.map(\.id) + ExternalAgents.shared.profiles.map(\.id) + agents.map(\.id)).subtracting([original].compactMap { $0 })
        if taken.contains(handle) { return String(localized: "@\(handle) is taken.") }
        return nil
    }
}

/// AI Studio's own agents: the built-in ones, then those the user made.
enum StudioAgents {
    @MainActor static var available: [AgentProfile] {
        profiles()
    }

    @MainActor static func profiles(selected: Set<String>? = nil) -> [AgentProfile] {
        AgentProfile.catalog(own + ExternalAgents.shared.profiles, selected: selected)
    }

    @MainActor static var own: [AgentProfile] { AgentProfile.builtIn + CustomAgents.shared.profiles }
}
