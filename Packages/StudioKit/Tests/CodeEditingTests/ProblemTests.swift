import CodeEditing
import Testing

@Test func problemRangesExcludeTheirEnd() {
    #expect(EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 1)))
    #expect(!EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 2)))
    #expect(!EditorProblem.contains(start: (0, 9), end: (1, 2), point: (1, 8)))
    #expect(EditorProblem.contains(start: (0, 2), end: (0, 2), point: (0, 2)))
    #expect(!EditorProblem.contains(start: (0, 2), end: (0, 2), point: (0, 3)))
}
