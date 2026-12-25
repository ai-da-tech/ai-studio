import Orchestration
import Testing

struct AgentRunStateTests {
    private func state(running: Bool = false, copy: Bool = false, starting: Bool = false,
                       approval: Bool = false, pausing: Bool = false, paused: Bool = false,
                       background: Bool = false, queue: Bool = false) -> AgentRunState {
        AgentRunState(running: running, preparingCopy: copy, starting: starting, approval: approval,
                      pauseRequested: pausing, waitingAtStep: paused, background: background, pausedMessages: queue)
    }

    @Test func lateReportWaitsEvenWhenTheStoppedQueueWasEmpty() {
        #expect(!state().acceptsReport(queuePaused: true))
        #expect(!state(background: true).acceptsReport(queuePaused: true))
        #expect(!state(copy: true).acceptsReport(queuePaused: false))
        #expect(!state(running: true).acceptsReport(queuePaused: false))
        #expect(state().acceptsReport(queuePaused: false))
    }

    @Test func stopAvailableThroughoutWork() {
        #expect(state(copy: true).canStop)
        #expect(state(starting: true).canStop)
        #expect(state(approval: true).canStop)
        #expect(state(background: true).canStop)
        #expect(!state().canStop)
        #expect(!state(queue: true).canStop)
    }

    @Test func waitingForUserTakesPriority() {
        #expect(state(running: true, approval: true, paused: true) == .awaitingApproval)
        #expect(state(running: true, pausing: true) == .pausing)
        #expect(state(running: true, pausing: true, paused: true) == .paused)
        #expect(state(paused: true) == .idle)
    }

    @Test func pausingQueueDoesNotPauseCurrentTurn() {
        #expect(state(running: true, queue: true) == .running)
        #expect(state(background: true, queue: true) == .background)
        #expect(state(queue: true) == .queuePaused)
    }
}
