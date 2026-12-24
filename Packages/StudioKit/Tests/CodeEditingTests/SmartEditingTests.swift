@testable import CodeEditing
import Foundation
import Testing

struct SmartEditingTests {
    @Test func selection() {
        let word = NSRange(location: 2, length: 1)
        #expect(SmartEditing.expanded("f(x, y)", word) == NSRange(location: 2, length: 4))
        #expect(SmartEditing.occurrences("😀x x", selections: [word], all: true).map(\.location) == [2, 4])
        #expect(SmartEditing.occurrences("😀x x", selections: [.init(location: 4, length: 1)], all: false).last == word)
    }

    @Test func commands() throws {
        func run(_ action: EditorAction, _ input: NSString, _ offset: Int = 0, _ paste: String? = nil) throws -> String {
            let edit = try #require(SmartEditing.edit(action, text: input, selection: .init(location: offset, length: 0), ext: "swift", paste: paste))
            return input.replacingCharacters(in: edit.range, with: edit.replacement)
        }
        #expect(try run(.join, "x\r\n  y\r\n") == "x y\r\n")
        #expect(try run(.finish, "  f([1") == "  f([1])\n  ")
        #expect(try run(.smartPaste, "  ", 2, "    a\n      b") == "  a\n    b")
        #expect(try run(.blockComment, "x") == "/*x*/")
        #expect(try run(.moveScopeDown, "func a() {}\n\nfunc b() {}") == "func b() {}\n\nfunc a() {}")
    }
}
