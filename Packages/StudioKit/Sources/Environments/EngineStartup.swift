import Foundation

/// Engine startup is opt-in, including upgrades from the old launch toggles.
public enum EngineStartup: String, CaseIterable, Sendable {
    case docker = "engineStartup.docker.automatic"
    case intel = "engineStartup.intel.automatic"
    case sandboxes = "engineStartup.sandboxes.automatic"

    public func automatic(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: rawValue)
    }

    public func allowsStart(manual: Bool, quitting: Bool, defaults: UserDefaults = .standard) -> Bool {
        !quitting && (manual || automatic(in: defaults))
    }
}
