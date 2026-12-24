import Debugging
import Testing

@Test func debugConsoleBurstAndSessionIsolation() {
    var first = DebugConsoleBuffer(limit: 4096)
    var second = DebugConsoleBuffer()
    second.append("paused")
    for i in 0..<50_000 { first.append("Flutter • \(i)\n") }
    #expect(first.text.utf8.count <= 4096)
    #expect(first.text.hasSuffix("Flutter • 49999\n"))
    #expect(!first.text.contains("\u{FFFD}"))
    #expect(first.resets > 0)
    #expect(second.text == "paused")
    let generation = first.resets
    first.append("restart", replacing: true)
    #expect(first.resets > generation && first.text == "restart")
    first.append(String(repeating: "🚀", count: 10_000) + "OK")
    #expect(first.text.utf8.count <= 2048)
    #expect(first.text.hasSuffix("🚀OK") && !first.text.contains("\u{FFFD}"))
}
