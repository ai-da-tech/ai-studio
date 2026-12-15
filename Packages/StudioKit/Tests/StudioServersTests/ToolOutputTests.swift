import Foundation
@testable import StudioServers
import Testing

@Test func answersGoAsJSONOnOneLine() throws {
    let text = try ToolOutput.text(["rows": [["id": 1, "name": "a/b"]], "count": 1] as [String: Any])
    #expect(text == #"{"count":1,"rows":[{"id":1,"name":"a/b"}]}"#)
}

@Test func anAnswerWithinTheLimitStaysWhole() throws {
    let long = String(repeating: "x", count: 5_000)
    #expect(try ToolOutput.text(long) == long)
    #expect(try ToolOutput.text(["value": long]) == #"{"value":""# + long + #""}"#)
}

@Test func aLongAnswerHasItsLongValuesShortened() throws {
    let rows = (0..<20).map { ["id": $0, "message": String(repeating: "m", count: 3_000)] as [String: Any] }
    let text = try ToolOutput.text(rows)
    #expect(text.count <= ToolOutput.limit + 400)
    #expect(text.contains("[2000 more characters]"))
    #expect(text.contains("AI Studio shortened this answer of"))
}

@Test func longDocumentsLoseTheirLongLinesFirstThenTheirTail() {
    let document = "{\n  _id: 1,\n  Message: \"" + String(repeating: "<x/>", count: 1_000) + "\"\n}"
    let few = Array(repeating: document, count: 5).joined(separator: "\n")
    let shortened = ToolOutput.capped(few)
    #expect(shortened.contains("_id: 1"))
    #expect(shortened.components(separatedBy: "more characters]").count == 6)
    #expect(!shortened.contains("\n… [AI Studio"))

    let many = Array(repeating: "{ _id: 1, name: 'short' }", count: 2_000).joined(separator: "\n")
    let cut = ToolOutput.capped(many)
    #expect(cut.count <= ToolOutput.limit + 300)
    #expect(cut.contains("\n… [AI Studio shortened this answer of"))
    #expect(cut.split(separator: "\n").dropLast().allSatisfy { $0 == "{ _id: 1, name: 'short' }" })
}
