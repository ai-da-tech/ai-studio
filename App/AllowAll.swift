import Foundation
import Observation

/// "Allow everything": where it is on, agents run every tool without asking, including the shell.
/// It is set per project and once for all chats; paid calls to teammates still ask, since they cost money.
@MainActor @Observable
final class AllowAll {
    static let shared = AllowAll()

    /// Where a session asks: a project's tasks, or the chats outside projects.
    enum Scope: Hashable {
        case project(UUID)
        case chats

        var key: String {
            switch self {
            case .project(let id): "AllowAll.project.\(id.uuidString)"
            case .chats: "AllowAll.chats"
            }
        }
    }

    private var on: Set<String>

    private init() {
        on = Set(UserDefaults.standard.stringArray(forKey: "AllowAll") ?? [])
    }

    func isOn(_ scope: Scope) -> Bool { on.contains(scope.key) }

    func set(_ isOn: Bool, for scope: Scope) {
        if isOn { on.insert(scope.key) } else { on.remove(scope.key) }
        UserDefaults.standard.set(on.sorted(), forKey: "AllowAll")
    }
}
