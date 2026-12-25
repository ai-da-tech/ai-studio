import Debugging
import Testing

@Suite @MainActor struct DebugRunTests {
    @Test func startupFailureIsVisibleInTheAgentSnapshot() async {
        let run = DebugRun(configuration: nil, name: "test")
        #expect(run.isLive && !run.isStopped)
        run.fail("source unavailable")
        let snapshot = await run.agentSnapshot()
        #expect(!run.isLive && !run.isStopped)
        #expect(snapshot.status.state == .failed("source unavailable"))
        #expect(snapshot.console.contains("source unavailable"))
    }
}
