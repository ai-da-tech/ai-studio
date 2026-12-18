/// Sample immediately when idle, and once per twelve animation frames when busy.
public struct ActivityPolling: Sendable {
    private var remaining = 0
    public init() {}
    public var shouldSample: Bool { remaining == 0 }

    public mutating func advance(working: Bool) -> Duration {
        guard working else {
            remaining = 0
            return .seconds(1)
        }
        remaining = remaining == 0 ? 11 : remaining - 1
        return .milliseconds(83)
    }
}
