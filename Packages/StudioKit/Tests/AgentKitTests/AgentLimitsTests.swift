import AgentKit
import Foundation
import Testing

@Test func everyAgentRunsUnderSettingsLimitsUnlessItHasItsOwn() throws {
    var limits = AgentLimits()
    #expect(AgentProfile.builtIn.allSatisfy { $0.maxSteps == 150 && $0.maxTokens == 32_000 })
    limits.steps = 200
    limits.ownSteps["review"] = 20
    limits.ownTokens["dev"] = 64_000
    var dev = AgentProfile.dev, review = AgentProfile.review
    limits.apply(to: &dev)
    limits.apply(to: &review)
    #expect((dev.maxSteps, dev.maxTokens) == (200, 64_000))
    #expect((review.maxSteps, review.maxTokens) == (20, 32_000))
    // Out of range is brought in; what was saved before a field existed takes the default.
    limits.ownSteps["review"] = 9_999
    #expect(limits.steps(for: "review") == 500)
    let old = try JSONDecoder().decode(AgentLimits.self, from: Data(#"{"steps":40}"#.utf8))
    #expect(old == AgentLimits(steps: 40))
}
