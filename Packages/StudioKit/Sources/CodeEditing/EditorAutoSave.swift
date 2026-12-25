import Foundation

@MainActor
public final class EditorAutoSave {
    public static let range = 1...60
    private(set) var pending: Task<Void, Never>?

    public init() {}

    public static func delay(in defaults: UserDefaults = .standard) -> Duration? {
        guard defaults.string(forKey: EditorSettings.Key.autoSave) == "delay" else { return nil }
        let seconds = defaults.object(forKey: EditorSettings.Key.autoSaveSeconds) as? Int ?? EditorSettings.Defaults.autoSaveSeconds
        return .seconds(min(range.upperBound, max(range.lowerBound, seconds)))
    }

    public func cancel() {
        pending?.cancel()
        pending = nil
    }

    public func schedule(after delay: Duration?, save: @escaping @MainActor () async -> Void) {
        cancel()
        guard let delay else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            // A later edit must not cancel a write already in progress.
            self.pending = nil
            await save()
        }
    }
}
