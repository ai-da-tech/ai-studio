import Foundation
@testable import Store
import Testing

@Suite struct ReviewExampleTests {
    @Test func hunkBoundariesAndProtectedFiles() throws {
        let diff = ".env.local\n@@ -1 +1 @@\n-x\n+y\n\nSources/Test.swift\n@@ -1 +1 @@\n-a\n+b\n@@ -3 +3 @@\n-c\n+d"
        let hunks = ReviewHunk.parse(diff, gitLab: false)
        #expect(hunks.map(\.path) == ["Sources/Test.swift", "Sources/Test.swift"])
        #expect(hunks[0].patch == "@@ -1 +1 @@\n-a\n+b")
        let lab = "diff --git a/t b/t\n--- a/t\n+++ b/t\n@@ -1 +1 @@\n-a\n+b"
        #expect(ReviewHunk.parse(lab, gitLab: true).first?.path == "t")
        #expect(throws: AnswerDataset.Problem.self) {
            try hunks[0].example(instruction: "check", editedPatch: "+password=example-value", answer: "BUG")
        }
    }

    @Test func preservesHoldoutAndRejectsOverlap() throws {
        let hunk = ReviewHunk(id: 0, path: "t", patch: "-a\n+b")
        func row(_ prompt: String) throws -> String {
            try hunk.example(instruction: prompt, editedPatch: hunk.patch, answer: "OK")
        }
        let original = ProjectDataset(files: try ["train", "valid", "test"].map(row))
        let updated = try original.addingTrainingExample(row("new"))
        #expect(updated.files[0].split(separator: "\n").count == 2)
        #expect(updated.files.suffix(2) == original.files.suffix(2))
        #expect(throws: AnswerDataset.Problem.self) { try original.addingTrainingExample(row("test")) }
    }
}
