import Testing
@testable import CodeEditing

@Suite struct InlineGhostTests {
    @Test func dropsFencesAndTrailingLines() {
        let answer = "```swift\nreturn value\n```\n"
        #expect(InlineGhost.cleaned(answer, after: "func f() {\n    ") == "return value")
    }

    @Test func dropsTheLineAlreadyTyped() {
        #expect(InlineGhost.cleaned("let total = items.count", after: "    let total = ") == "items.count")
    }

    @Test func keepsAtMostTwelveLines() {
        let answer = (1...20).map { "line\($0)" }.joined(separator: "\n")
        #expect(InlineGhost.cleaned(answer, after: "").components(separatedBy: "\n").count == 12)
    }
}

extension InlineGhostTests {
    @Test func blockIndentAndOverlap() {
        #expect(InlineGhost.cleaned("    return 42\r\n}", after: "func answer() {\n    ", before: "\n}") == "return 42")
        #expect(InlineGhost.cleaned("call(value)", after: "call(", before: ")") == "value")
        #expect(InlineGhost.firstLine("a\nb\nc") == "a")
        #expect(InlineGhost.firstLine("\n    b\n    c") == "\n    b")
        #expect(InlineGhost.firstLine("final") == "final")
    }

    @Test func testDraftUsesSelectionAndCorrectTestFile() {
        let draft = TestDraft(file: "math.py", source: "def twice(x): return x * 2")
        #expect(draft.suggestedName == "test_math.py")
        #expect(draft.framework == "pytest")
        #expect(draft.prompt(framework: "unittest").contains("unittest"))
        #expect(draft.prompt(framework: "pytest").contains(draft.source))
        #expect(TestDraft(file: "a.go", source: "").suggestedName == "a_test.go")
        #expect(TestDraft(file: "a.ts", source: "").suggestedName == "a.test.ts")
        #expect(TestDraft.code("```py\nassert twice(2) == 4\n```\nExplanation") == "assert twice(2) == 4")
    }
}

extension InlineGhostTests {
    @Test func offlineTestExamples() {
        let draft = TestDraft(file: "numbers.py", source: "def twice(x): return x * 2")
        #expect(draft.functionName == "twice")
        #expect(draft.example(expression: "twice(3)", expected: "6") == "from numbers import twice\n\ndef test_twice():\n    assert twice(3) == 6")
        #expect(draft.example(expression: "", expected: "6") == nil)
        #expect(TestDraft(file: "filter.ts", source: "export const valid = () => true").example(expression: "valid()", expected: "true")?.contains("expect(valid()).toEqual(true)") == true)
        #expect(TestDraft(file: "a.swift", source: "func answer() -> Int { 42 }").example(expression: "answer()", expected: "42")?.contains("#expect(answer() == 42)") == true)
    }
}
