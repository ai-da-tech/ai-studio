import Foundation
import Store
import Testing

@Test func failedReplacementPreservesOriginalAttachments() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let folder = root.appending(path: "task")
    let source = root.appending(path: "notes.txt")
    try "original".write(to: source, atomically: true, encoding: .utf8)
    let files = try AttachmentFiles.replace(in: folder, with: [source])
    let original = try #require(files.first)
    try "replacement".write(to: source, atomically: true, encoding: .utf8)
    #expect(throws: (any Error).self) {
        try AttachmentFiles.replace(in: folder, with: [source, root.appending(path: "missing")])
    }
    #expect(try String(contentsOf: original, encoding: .utf8) == "original")
    let extra = try AttachmentFiles.replace(in: folder, with: [source, original])
    #expect(extra.first?.lastPathComponent == "notes 2.txt")
    #expect(try String(contentsOf: original, encoding: .utf8) == "original")
}
