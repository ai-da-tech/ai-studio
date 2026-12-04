import AppIntents
import Foundation

/// What AI Studio does while a Focus is on, chosen in System Settings → Focus → Focus Filters. The system sets it
/// when the Focus starts and sets the defaults back when it ends.
struct StudioFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Set AI Studio’s Focus"
    static let description: IntentDescription? = IntentDescription("Pause automations and quiet AI Studio’s notifications while this Focus is on.")

    @Parameter(title: "Pause automations", description: "Scheduled, new-commit and calendar automations wait; running one by hand or from Shortcuts still works.", default: false)
    var pausesAutomations: Bool

    @Parameter(title: "Notifications", default: .all)
    var notifications: FocusNotifications

    var displayRepresentation: DisplayRepresentation {
        let automations: LocalizedStringResource = pausesAutomations ? "Automations paused" : "Automations run"
        let shown: LocalizedStringResource = switch notifications {
        case .all: "all notifications"
        case .needsYou: "only what needs you"
        case .none: "no notifications"
        }
        return DisplayRepresentation(title: automations, subtitle: shown)
    }

    func perform() async throws -> some IntentResult {
        FocusSettings.pausesAutomations = pausesAutomations
        FocusSettings.notifications = notifications
        return .result()
    }
}

enum FocusNotifications: String, AppEnum {
    case all, needsYou, none

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Notifications"
    static let caseDisplayRepresentations: [FocusNotifications: DisplayRepresentation] = [
        .all: "All",
        .needsYou: "Only what needs you",
        .none: "None",
    ]
}

/// The Focus filter's choice now; kept in user defaults, so it holds across launches until the Focus ends.
enum FocusSettings {
    private static let pauseKey = "FocusPausesAutomations"
    private static let notificationsKey = "FocusNotifications"

    static var pausesAutomations: Bool {
        get { UserDefaults.standard.bool(forKey: pauseKey) }
        set { UserDefaults.standard.set(newValue, forKey: pauseKey) }
    }

    static var notifications: FocusNotifications {
        get { UserDefaults.standard.string(forKey: notificationsKey).flatMap(FocusNotifications.init) ?? .all }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: notificationsKey) }
    }

    /// Whether a notification shows under the Focus.
    static func allows(needsYou: Bool) -> Bool {
        switch notifications {
        case .all: true
        case .needsYou: needsYou
        case .none: false
        }
    }
}
