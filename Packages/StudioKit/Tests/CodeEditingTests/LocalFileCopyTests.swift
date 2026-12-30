import CodeEditing
import Foundation
import Testing

@Test func copyPreservesExistingFiles() throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appending(path: UUID().uuidString)
    let other = folder.appending(path: "other")
    try manager.createDirectory(at: other, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: folder) }
    let file = folder.appending(path: "file.test.swift")
    try Data([1]).write(to: file)
    let first = try LocalFileCopy.copy(file, into: folder)
    #expect(first.lastPathComponent == "file.test 2.swift")
    try Data([2]).write(to: file)
    #expect(try LocalFileCopy.copy(file, into: folder).lastPathComponent == "file.test 3.swift")
    #expect(try Data(contentsOf: first) == Data([1]))
    #expect(try LocalFileCopy.copy(file, into: other).lastPathComponent == file.lastPathComponent)
    #expect(throws: (any Error).self) { try LocalFileCopy.copy(folder, into: other) }
}
