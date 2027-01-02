import CodeEditing
import Foundation
import Testing

@Test func trashMatchesOnlySelectedSubtree() {
    let target = LocalTrashTarget(URL(filePath: "/work/no git/", directoryHint: .isDirectory))
    #expect(target.includes(URL(filePath: "/work/no git")))
    #expect(target.includes(URL(filePath: "/work/no git/.ignored/file.swift")))
    #expect(!target.includes(URL(filePath: "/work/no git backup/file.swift")))
    #expect(!target.includes(URL(filePath: "/work")))
    let file = LocalTrashTarget(URL(filePath: "/work/untracked.txt"))
    #expect(file.includes(file.url))
    #expect(!file.includes(URL(filePath: "/work/untracked.txt.bak")))
}
