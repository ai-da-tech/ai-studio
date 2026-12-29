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
    #expect(throws: CocoaError.self) {
        try AttachmentFiles.replace(in: folder, with: [source]) { throw CocoaError(.fileWriteUnknown) }
    }
    #expect(try String(contentsOf: original, encoding: .utf8) == "original")
    let fresh = root.appending(path: "new")
    #expect(throws: CocoaError.self) {
        try AttachmentFiles.replace(in: fresh, with: [source]) { throw CocoaError(.fileWriteUnknown) }
    }
    #expect(!FileManager.default.fileExists(atPath: fresh.path))
    let extra = try AttachmentFiles.replace(in: folder, with: [source, original])
    #expect(extra.first?.lastPathComponent == "notes 2.txt")
    #expect(try String(contentsOf: original, encoding: .utf8) == "original")
}

@Test @MainActor func stalePreviewCannotOverwriteReplacement() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let folder = root.appending(path: "task")
    let source = root.appending(path: "screen.png")
    let preview = folder.appending(path: ".screen.png.txt")
    try Data([1]).write(to: source)
    _ = try AttachmentFiles.replace(in: folder, with: [source])
    try Data([2]).write(to: source)
    _ = try AttachmentFiles.replace(in: folder, with: [source])
    try await AttachmentFiles.publishPreview(Data("new".utf8), to: preview) { true }
    try await AttachmentFiles.publishPreview(Data("old".utf8), to: preview) { false }
    #expect(try String(contentsOf: preview, encoding: .utf8) == "new")
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["screen.png", "task"])
}
