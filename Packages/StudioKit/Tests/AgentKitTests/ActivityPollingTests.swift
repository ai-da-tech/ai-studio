import AgentKit
import Testing

@Test func pollingResumesAfterEveryIdlePeriod() {
    var poll = ActivityPolling()
    for _ in 0..<3 {
        for _ in 0..<5 {
            #expect(poll.shouldSample)
            #expect(poll.advance(working: false) == .seconds(1))
        }
        for frame in 0..<24 {
            #expect(poll.shouldSample == (frame % 12 == 0))
            #expect(poll.advance(working: true) == .milliseconds(83))
        }
    }
}
