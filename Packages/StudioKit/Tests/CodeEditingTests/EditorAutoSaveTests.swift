import Foundation
import Testing
@testable import CodeEditing

@Suite @MainActor struct EditorAutoSaveTests {
    @Test func settingsRespectManualAndFocusModes() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for mode in ["off", "focus", "unknown"] {
            defaults.set(mode, forKey: EditorSettings.Key.autoSave)
            #expect(EditorAutoSave.delay(in: defaults) == nil)
        }
        defaults.set("delay", forKey: EditorSettings.Key.autoSave)
        #expect(EditorAutoSave.delay(in: defaults) == .seconds(2))
        for (input, expected) in [(0, 1), (12, 12), (90, 60)] {
            defaults.set(input, forKey: EditorSettings.Key.autoSaveSeconds)
            #expect(EditorAutoSave.delay(in: defaults) == .seconds(expected))
        }
    }

    @Test func onlyLastEditIsSavedAndDisablingCancelsPendingWrite() async throws {
        let timer = EditorAutoSave()
        var saved: [Int] = []
        for i in 1...10 { timer.schedule(after: .milliseconds(5)) { saved.append(i) } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(saved == [10])
        timer.schedule(after: .milliseconds(5)) { saved.append(11) }
        timer.schedule(after: nil) { saved.append(12) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(saved == [10])
    }
}
