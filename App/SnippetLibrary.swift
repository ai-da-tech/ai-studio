import CodeEditing
import Foundation

@MainActor
enum SnippetLibrary {
    static let store: UserDefaults = {
        guard let shared = UserDefaults(suiteName: "tech.ai-da.shared.editor") else { return .standard }
        let key = UserSnippet.storageKey
        if let data = UserDefaults.standard.data(forKey: key), !UserDefaults.standard.bool(forKey: key + ".migrated") {
            var items = UserSnippet.read(shared.data(forKey: key) ?? Data())
            for snippet in UserSnippet.read(data) where !items.contains(where: { $0.id == snippet.id }) {
                var copy = snippet
                if items.contains(where: copy.conflicts) {
                    copy.hotkey = nil
                    while items.contains(where: copy.conflicts) { copy.trigger += "_" }
                }
                items.append(copy)
            }
            if let encoded = try? JSONEncoder().encode(items) {
                shared.set(encoded, forKey: key)
                UserDefaults.standard.set(true, forKey: key + ".migrated")
            }
        }
        return shared
    }()
}
