import Foundation

/// Reuse existing explicit launch choices. An unconfigured engine requires a manual start.
public enum EngineStartup: String, CaseIterable, Sendable {
    case docker = "DockerEngineStartsWithStudio"
    case intel = "DockerIntelEngineStartsWithStudio"
    case sandboxes = "sandboxes.startAtLaunch"

    public func automatic(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: rawValue)
    }

    public func allowsStart(manual: Bool, quitting: Bool, defaults: UserDefaults = .standard) -> Bool {
        !quitting && (manual || automatic(in: defaults))
    }
}
