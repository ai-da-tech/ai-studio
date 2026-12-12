import Foundation

/// An error a provider gives when asking again soon may work: overloaded, rate-limited, a server hiccup.
public protocol TransientError: Error {
    /// Whether asking again may work.
    var isTransient: Bool { get }
    /// How long the provider asked to wait (its `retry-after`), when it said.
    var retryAfter: TimeInterval? { get }
}

/// When a model request that failed is asked again, and after how long.
public enum Retry {
    /// Asked again at most this many times before the run fails.
    public static let attempts = 4
    /// The longest wait between two tries, whatever the provider asks.
    static let longestWait: TimeInterval = 60

    /// The wait before try `attempt + 1` (attempt counts from 0), or nil when the error is not worth another try:
    /// a provider's transient error, a dropped or timed-out connection, a stream that ended without its turn.
    public static func delay(for error: any Error, attempt: Int) -> TimeInterval? {
        guard attempt < attempts else { return nil }
        let backoff = min(2 * pow(2, Double(attempt)), 30)
        switch error {
        case is CancellationError:
            return nil
        case let transient as any TransientError:
            guard transient.isTransient else { return nil }
            return min(transient.retryAfter ?? backoff, longestWait)
        case let url as URLError:
            let dropped: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
                                                .dnsLookupFailed, .cannotFindHost, .secureConnectionFailed]
            return dropped.contains(url.code) ? backoff : nil
        case AgentError.incompleteTurn:
            return backoff
        default:
            return nil
        }
    }
}
