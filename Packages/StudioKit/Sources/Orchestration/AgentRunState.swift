/// The most actionable state of a conversation. A running turn may also have a paused queue.
public enum AgentRunState: Sendable, Equatable {
    case idle, preparingCopy, starting, running, pausing, paused, awaitingApproval, background, queuePaused

    public init(running: Bool, preparingCopy: Bool, starting: Bool, approval: Bool,
                pauseRequested: Bool, waitingAtStep: Bool, background: Bool, pausedMessages: Bool) {
        if approval { self = .awaitingApproval }
        else if waitingAtStep && running { self = .paused }
        else if pauseRequested && running { self = .pausing }
        else if preparingCopy { self = .preparingCopy }
        else if starting { self = .starting }
        else if running { self = .running }
        else if background { self = .background }
        else if pausedMessages { self = .queuePaused }
        else { self = .idle }
    }

    public func acceptsReport(queuePaused: Bool) -> Bool {
        guard !queuePaused else { return false }
        return self == .idle || self == .background
    }

    public var canStop: Bool { self != .idle && self != .queuePaused }
}
