import Observation
import Secrets

/// Whether AI Studio's secrets have been read this launch, for views to draw again once they are. They are read once,
/// off the main thread, at launch: after a new build the keychain asks first, and a view that read them itself would
/// hold the whole window until the question was answered.
@MainActor
@Observable
final class SecretPresence {
    static let shared = SecretPresence()
    private(set) var loaded = false

    /// Starts the read; called once at launch.
    func preload() {
        Task.detached(priority: .userInitiated) {
            KeychainSecret.preload()
            await MainActor.run { SecretPresence.shared.loaded = true }
        }
    }
}

extension KeychainSecret {
    /// Whether it's saved, as a view asks: never waits on the keychain; nil until the secrets are read. The view
    /// draws again when they are.
    @MainActor var isSavedForView: Bool? {
        _ = SecretPresence.shared.loaded
        return isSavedIfKnown
    }
}
