import Foundation
@testable import CodeEditing
import Testing

@Test func problemRangesExcludeTheirEnd() {
    #expect(EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 1)))
    #expect(!EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 2)))
    #expect(!EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 8)))
    #expect(EditorProblem.contains(start: (0, 2), end: (0, 2), point: (0, 2)))
    #expect(!EditorProblem.contains(start: (0, 2), end: (0, 2), point: (0, 3)))
}

@Test func unorderedDiagnosticsInLargeFiles() {
    let count = 50_000
    let text = String(repeating: "🧪я\r\n", count: count) + "a\rb\n"
    func issue(_ line: Int, _ column: Int, _ last: Int, _ end: Int) -> EditorProblem {
        EditorProblem(start: (line, column), end: (last, end), severity: .error, message: "test")
    }
    let many = stride(from: count - 1, through: 0, by: -10).map { issue($0, 2, $0, 3) }
    let cross = issue(count, 1, count + 1, 1)
    let eof = issue(count + 2, 0, count + 2, 0)
    let index = DiagnosticLines(text, problems: many + [cross, eof])
    #expect(many.allSatisfy { index.range(for: $0) == NSRange(location: $0.start.line * 5 + 2, length: 1) })
    #expect(index.range(for: cross) == NSRange(location: count * 5 + 1, length: 2))
    #expect(index.range(for: eof) == NSRange(location: text.utf16.count, length: 0))
    #expect(index.range(for: issue(count, 2, count, 3)) == nil)
}
