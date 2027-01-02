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

@Test func folderStampsTrackExternalDeletesAndRestores() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let child = root.appending(path: "No Git", directoryHint: .isDirectory)
    let file = child.appending(path: "untracked.txt")
    try manager.createDirectory(at: child, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    try Data("test".utf8).write(to: file)
    let folders = [root, child]
    let before = await FileSynchronization.Stamp.folders(folders)
    try manager.removeItem(at: file)
    let removed = await FileSynchronization.Stamp.folders(folders)
    #expect(removed[child] != before[child])
    #expect(removed[root] == before[root])
    try manager.removeItem(at: child)
    let missing = await FileSynchronization.Stamp.folders(folders)
    #expect(missing[child] == nil)
    #expect(missing[root] != removed[root])
    try manager.createDirectory(at: child, withIntermediateDirectories: false)
    let restored = await FileSynchronization.Stamp.folders(folders)
    #expect(restored[child] != nil)
}
