import AgentKit
import Foundation
import Observation

/// Each role's mode — Manual, Accept edits, Plan or Auto — that a conversation starts in; ⇧Tab under the message
/// field changes it for that conversation, and its menu can make the change the role's.
@MainActor @Observable
final class AgentModes {
    static let shared = AgentModes()

    /// Where a session runs: a project's tasks, or the chats outside projects.
    enum Scope: Hashable {
        case project(UUID)
        case chats

        /// The key the former "Allow everything" switch kept it under.
        var legacyKey: String {
            switch self {
            case .project(let id): "AllowAll.project.\(id.uuidString)"
            case .chats: "AllowAll.chats"
            }
        }
    }

    private static let key = "AgentModes"
    private var chosen: [String: String]
    /// Where everything was allowed before modes: a role without a mode of its own starts in Auto there.
    private let allowedAll: Set<String>

    private init() {
        chosen = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        allowedAll = Set(UserDefaults.standard.stringArray(forKey: "AllowAll") ?? [])
    }

    /// The mode the role's conversations start in here.
    func mode(for agentID: String, in scope: Scope = .chats) -> AgentMode {
        if let own = chosen[agentID].flatMap(AgentMode.init(rawValue:)) { return own }
        return allowedAll.contains(scope.legacyKey) ? .auto : AgentMode.suggested(for: agentID)
    }

    /// Whether the user chose the role's mode, rather than its suggested one.
    func isChosen(_ agentID: String) -> Bool { chosen[agentID] != nil }

    /// Makes `mode` the role's; nil goes back to the one suggested for it.
    func set(_ mode: AgentMode?, for agentID: String) {
        chosen[agentID] = mode?.rawValue
        UserDefaults.standard.set(chosen, forKey: Self.key)
    }
}

extension AgentMode {
    var title: LocalizedStringResource {
        switch self {
        case .manual: "Manual"
        case .acceptEdits: "Accept edits"
        case .plan: "Plan"
        case .auto: "Auto"
        }
    }

    var summary: LocalizedStringResource {
        switch self {
        case .manual: "Asks before edits and most commands"
        case .acceptEdits: "Edits files without asking; asks before commands"
        case .plan: "Explores, then presents a plan before editing"
        case .auto: "Runs what it judges lower-risk; rarely asks"
        }
    }

    var symbol: String {
        switch self {
        case .manual: "hand.raised"
        case .acceptEdits: "pencil.line"
        case .plan: "list.bullet.clipboard"
        case .auto: "bolt.fill"
        }
    }

    /// The modes an ACP agent may call this one, first found first.
    var agentNames: [String] {
        switch self {
        case .manual: ["default", "manual", "ask"]
        case .acceptEdits: ["acceptEdits", "accept_edits", "edit"]
        case .plan: ["plan", "architect"]
        case .auto: ["auto", "acceptEdits", "accept_edits", "code"]
        }
    }
}
