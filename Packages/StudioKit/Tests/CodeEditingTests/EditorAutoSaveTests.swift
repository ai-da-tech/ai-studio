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
        var writes: [Task<Void, Never>] = []
        for i in 1...10 {
            timer.schedule(after: .milliseconds(5)) { saved.append(i) }
            writes.append(try #require(timer.pending))
        }
        for write in writes { await write.value }
        #expect(saved == [10])
        timer.schedule(after: .milliseconds(5)) { saved.append(11) }
        let cancelled = try #require(timer.pending)
        timer.schedule(after: nil) { saved.append(12) }
        await cancelled.value
        #expect(timer.pending == nil)
        #expect(saved == [10])
    }
}
