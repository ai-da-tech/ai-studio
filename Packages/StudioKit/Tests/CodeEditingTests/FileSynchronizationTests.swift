import CodeEditing
import Foundation
import Testing

@Test func externalEditsRespectUnsavedText() {
    func action(_ edited: String, _ disk: String) -> FileSynchronization {
        .compare(saved: "old", edited: edited, disk: Data(disk.utf8))
    }
    #expect(action("old", "new") == .reload)
    #expect(action("mine", "new") == .conflict)
    #expect(action("mine", "old") == .unchanged)
    #expect(action("mine", "mine") == .synchronized)
    #expect(action("old", "") == .reload)
    #expect(action("old", "\0") == .unsupported)
    #expect(action("é", "e\u{301}") == .conflict)
}

@Test func fileStampTracksReplacementDeletionAndRecreation() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("one".utf8).write(to: url)
    let first = await FileSynchronization.Stamp.read(url)
    #expect(first != nil)
    try Data("two".utf8).write(to: url, options: .atomic)
    let second = await FileSynchronization.Stamp.read(url)
    #expect(second != nil && second != first)
    try FileManager.default.removeItem(at: url)
    #expect(await FileSynchronization.Stamp.read(url) == nil)
    try Data("new".utf8).write(to: url)
    #expect(await FileSynchronization.Stamp.read(url) != nil)
}

@Test func editorDirtyChecksPreserveBytesAcrossEditsAndUndo() {
    let source = String(repeating: "let title = \"Привет 👋\"\n", count: 7500)
    var edited = source
    #expect(FileSynchronization.sameBytes(source, edited))
    edited.replaceSubrange(edited.index(before: edited.endIndex)..., with: " ")
    #expect(!FileSynchronization.sameBytes(source, edited))
    edited.replaceSubrange(edited.index(before: edited.endIndex)..., with: "\n")
    #expect(FileSynchronization.sameBytes(source, edited))
    #expect(!FileSynchronization.sameBytes("é", "e\u{301}"))
    #expect(!FileSynchronization.sameBytes("a\0b", "a\0c"))
    #expect(FileSynchronization.sameBytes("", ""))
    #expect(!FileSynchronization.sameBytes("", "a"))
}
