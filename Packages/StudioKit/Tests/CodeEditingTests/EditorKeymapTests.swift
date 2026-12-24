import AppKit
@testable import CodeEditing
import Testing

struct EditorKeymapTests {
    @Test func profilesAreConsistent() {
        var map = EditorKeymap()
        #expect(map[.definition]?.display == "F12")
        for profile in [false, true] {
            map.jetBrains = profile
            for action in EditorAction.allCases {
                guard let shortcut = map[action] else { continue }
                #expect(shortcut.available)
                #expect(map.action(for: shortcut) == action)
            }
        }
        #expect(map[.definition]?.display == "⌘B")
        #expect(map[.rename]?.display == "⇧F6")
        #expect(map[.usages]?.display == "⌥F7")
        #expect(map[.format]?.display == "⌥⌘L")
    }

    @Test func persistenceAndConflicts() throws {
        var map = EditorKeymap()
        let binding = EditorShortcut("d", .command)
        func assign(_ key: EditorShortcut?, _ action: EditorAction) -> Bool { map.assign(key, to: action) }
        #expect(!assign(binding, .selectLine))
        #expect(!assign(EditorShortcut("s", .command), .duplicate))
        #expect(!assign(EditorShortcut("a", []), .duplicate))
        #expect(!assign(EditorShortcut("1", [.control, .option]), .duplicate))
        #expect(assign(nil, .duplicate))
        #expect(assign(binding, .selectLine))
        map.jetBrains = true
        #expect(map[.duplicate] == binding)
        #expect(assign(nil, .format))
        var loaded = try #require(EditorKeymap(rawValue: map.rawValue))
        #expect(loaded.jetBrains)
        #expect(loaded[.format] == nil)
        loaded.reset()
        #expect(loaded[.format] != nil)
        loaded.jetBrains = false
        #expect(loaded[.selectLine] == binding)
        #expect(loaded[.duplicate] == nil)
        loaded.reset()
        #expect(loaded == EditorKeymap())
        #expect(EditorKeymap(rawValue: "invalid") == nil)
    }
}
