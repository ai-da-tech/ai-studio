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
