import Testing
@testable import AgentKit

@Test func numbersFromModelsBecomeIntsWithoutStoppingTheApp() {
    #expect(JSONValue.number(42.9).intValue == 42)
    #expect(JSONValue.number(-3).intValue == -3)
    #expect(JSONValue.number(1e300).intValue == 9_007_199_254_740_992)
    #expect(JSONValue.number(-1e300).intValue == -9_007_199_254_740_992)
    #expect(JSONValue.number(.nan).intValue == nil)
    #expect(JSONValue.string("5").intValue == nil)
    // Arithmetic around the bound doesn't overflow.
    #expect(JSONValue.number(1e300).intValue! + JSONValue.number(1e300).intValue! > 0)
}
