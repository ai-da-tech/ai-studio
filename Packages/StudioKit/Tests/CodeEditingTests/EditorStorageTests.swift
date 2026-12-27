@testable import CodeEditing
import Foundation
import Testing

struct EditorStorageTests {
    @Test func snapshots() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LocalHistory(root: dir)
        let file = dir.appending(path: "file")
        for i in 1...31 { try await store.record(file, text: "\(i)") }
        try await store.record(file, text: "31")
        try await store.record(file, text: "31", label: "checkpoint")
        let list = try await store.versions(file)
        #expect(list.count == 30)
        #expect(list.first?.label == "checkpoint")
        #expect(list.last?.text == "3")
        try await store.clear(file)
        #expect(try await store.versions(file).isEmpty)
    }

    @MainActor @Test func session() {
        let key = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let session = EditorSession()
        session.load(key)
        let file = URL(filePath: "/tmp/example.swift")
        let place = EditorSession.Place(file, 8, 2)
        session.visit(file)
        session.edit(place)
        session.toggle(place)
        session.state.tabs = [file]
        session.state.pinned.insert(file)
        session.flush()
        let copy = EditorSession()
        copy.load(key)
        #expect(copy.state == session.state)
        copy.toggle(place)
        #expect(copy.state.bookmarks.isEmpty)
        copy.flush()
    }
}

@Test func damagedSnapshotDoesNotBlockHistory() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = LocalHistory(root: dir)
    let file = dir.appending(path: "file")
    try await store.record(file, text: "one")
    try await store.record(file, text: "two")
    let folder = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let newest = try #require(files.max { $0.path < $1.path })
    try Data("bad".utf8).write(to: newest)
    let result = try await store.read(file)
    #expect(result.hasDamage)
    #expect(result.versions.map(\.text) == ["one"])
    try await store.record(file, text: "three")
    #expect(try await store.versions(file).map(\.text) == ["three", "one"])
}
