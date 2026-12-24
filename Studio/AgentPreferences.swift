import Foundation

enum MCPPreference {
    static let key = "PreferProjectMCPTools"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// What Send does with a message written while the agent works, chosen in Settings → Agents at Work; the composer's second
/// button (⌥⌘↩) does the other of adding it and starting a subtask.
enum WhileWorking: String, CaseIterable, Identifiable {
    /// Into the work under way: the agent reads it at its next step.
    case add
    /// Kept until the agent's turn ends, then sent as the next message.
    case queue
    /// A subtask of its own, with an agent beside this work; in a chat, which has no subtasks, added to the work.
    case subtask

    static let key = "WhileWorking"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .add: "text.badge.plus"
        case .queue: "clock"
        case .subtask: "arrow.triangle.branch"
        }
    }

    /// The composer button's help.
    var help: String {
        switch self {
        case .add: String(localized: "Add to the work under way: the agent reads it at its next step and takes it into account, or gives a separate job to a subagent")
        case .queue: String(localized: "Send it when the agent is done with this turn")
        case .subtask: String(localized: "Start it as a subtask, with an agent of its own beside this work")
        }
    }

    var title: String {
        switch self {
        case .add: String(localized: "Add it to the work under way")
        case .queue: String(localized: "Send it when the agent is done")
        case .subtask: String(localized: "Start a subtask")
        }
    }
}

/// How an agent's request for a tool reaches the user when they aren't looking at its task, chosen in Settings → Agents at Work.
enum ApprovalStyle: String, CaseIterable, Identifiable {
    /// At once in a small floating window, which takes no focus; no notification.
    case window
    /// A notification with Allow once and Deny; a click shows the floating window.
    case notification
    /// A notification with Allow once and Deny; a click opens the task in the main window.
    case task

    static let key = "ApprovalStyle"

    static var chosen: ApprovalStyle { UserDefaults.standard.string(forKey: key).flatMap(ApprovalStyle.init) ?? .notification }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .window: String(localized: "Floating window at once")
        case .notification: String(localized: "Notification, a click shows the window")
        case .task: String(localized: "Notification, a click opens the task")
        }
    }
}
