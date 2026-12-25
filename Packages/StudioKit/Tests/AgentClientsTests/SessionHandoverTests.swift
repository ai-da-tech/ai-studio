import Testing
@testable import AgentClients

@Suite struct SessionHandoverTests {
    @Test func overTheLimitStartsNew() {
        #expect(SessionHandover.exceeded(limit: 80_000, context: 90_000, lastFinish: "end_turn") == 90_000)
    }
    @Test func atOrUnderTheLimitGoesOn() {
        #expect(SessionHandover.exceeded(limit: 80_000, context: 80_000, lastFinish: "end_turn") == nil)
        #expect(SessionHandover.exceeded(limit: 80_000, context: 10_000, lastFinish: "end_turn") == nil)
    }
    @Test func offOrUnknownGoesOn() {
        #expect(SessionHandover.exceeded(limit: 0, context: 500_000, lastFinish: "end_turn") == nil)
        #expect(SessionHandover.exceeded(limit: 80_000, context: nil, lastFinish: "end_turn") == nil)
    }
    @Test func stoppedTurnOrResumeGoesOn() {
        #expect(SessionHandover.exceeded(limit: 80_000, context: 90_000, lastFinish: "budget") == nil)
        #expect(SessionHandover.exceeded(limit: 80_000, context: 90_000, lastFinish: "cancelled") == nil)
        #expect(SessionHandover.exceeded(limit: 80_000, context: 90_000, lastFinish: "end_turn", resuming: true) == nil)
    }
    @Test func acpGaugeFeedsTheDecision() {
        var estimate = ACPUsageEstimate()
        estimate.told(used: 150_000)
        #expect(SessionHandover.exceeded(limit: 120_000, context: estimate.context, lastFinish: "end_turn") != nil)
    }
}
