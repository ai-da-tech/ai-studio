@testable import CodeEditing
import AppKit
import Testing

struct LineCommandTests {
    private func check(_ command: LineCommand, _ source: String, _ at: Int, _ length: Int,
                       _ expected: String, _ cursor: Int, _ selected: Int = 0) throws {
        let edit = try #require(command.edit(source as NSString, selection: NSRange(location: at, length: length)))
        #expect((source as NSString).replacingCharacters(in: edit.range, with: edit.replacement) == expected)
        #expect(edit.selection == NSRange(location: cursor, length: selected))
    }

    @Test func duplicateAndDelete() throws {
        try check(.duplicate, "😀я", 2, 0, "😀я\n😀я", 6)
        try check(.duplicate, "a😀b", 1, 2, "a😀😀b", 3, 2)
        try check(.duplicate, "a\r\n", 3, 0, "a\r\n\r\n", 5)
        try check(.delete, "a\r\nb", 3, 0, "a", 1)
        try check(.delete, "a\nb\nc", 0, 4, "c", 0)
        try check(.delete, "a\n", 2, 0, "a", 1)
        try check(.delete, "one", 0, 0, "", 0)
    }

    @Test func moveBlock() throws {
        try check(.down, "a\nb\ncc", 0, 4, "cc\na\nb", 3, 3)
        try check(.up, "cc\na\nb", 3, 3, "a\nb\ncc", 0, 3)
        try check(.down, "ab\r\n😀", 1, 0, "😀\r\nab", 5)
        try check(.up, "a\n", 2, 0, "\na", 0)
        for action in [LineCommand.up, .down, .delete] {
            #expect(action.edit("", selection: NSRange(location: 0, length: 0)) == nil)
        }
    }

    @Test func indentation() throws {
        try check(.above, "\tfoo", 2, 0, "\t\n\tfoo", 1)
        try check(.below, "a\r\n  b", 4, 0, "a\r\n  b\r\n  ", 10)
        try check(.below, "a\n  b\nc", 0, 6, "a\n  b\n  \nc", 8)
    }

    @Test @MainActor func shortcuts() throws {
        let key = EditorCommandCoordinator.key("в", code: 2)
        let map = EditorKeymap()
        #expect(map.action(for: .init(key, .command)) == .duplicate)
        #expect(map.action(for: .init(key, [.command, .shift])) == nil)
        #expect(map.action(for: .init("\u{f701}", [.option, .shift])) == .down)
        #expect(map.action(for: .init("\u{f700}", [.option, .shift])) == .up)
        #expect(map.action(for: .init("\r", [.command, .option])) == .above)
        #expect(map.action(for: .init("\r", .shift)) == .below)
        #expect(map.action(for: .init("\u{7f}", .command)) == .delete)
        try check(.toggleCase, "ß", 0, 1, "SS", 0, 2)
    }
}
