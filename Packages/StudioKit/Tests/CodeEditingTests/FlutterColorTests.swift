import CodeEditing
import Foundation
import Testing

struct FlutterColorTests {
    @MainActor @Test func preservesAlphaAndUTF16Offsets() throws {
        let text = "a\r\n😀 Color(0x80aBcD12), Color(0xFFFFFFFF)"
        let literal = try #require(FlutterColor.at(line: 1, column: 8, in: text))
        #expect(literal.argb == 0x80abcd12)
        #expect((text as NSString).substring(with: literal.digits) == "80aBcD12")
        #expect(FlutterColor.at(line: 1, column: 30, in: text)?.argb == 0xffffffff)
        #expect(FlutterColor.at(line: 0, column: 0, in: "Color(0x123)") == nil)
        #expect(FlutterColor.at(line: 1, column: 0, in: text) == nil)
    }
}
