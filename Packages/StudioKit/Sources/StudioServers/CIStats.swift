import Foundation

/// How GitLab's and GitHub's CI tools sum up a period the same way: durations as count, mean, 95th percentile and
/// longest in whole seconds, success rates in percent, and how a period changed from the one before.
enum CIStats {
    /// `{"count", "avg", "p95", "max"}` of durations in seconds; `{"count": 0}` when there are none.
    static func summary(_ values: [Double]) -> [String: Any] {
        guard !values.isEmpty else { return ["count": 0] }
        let sorted = values.sorted()
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        return ["count": sorted.count, "avg": seconds(mean), "p95": seconds(percentile(sorted, 0.95)), "max": seconds(sorted.last ?? 0)]
    }

    /// The nearest-rank percentile of values sorted ascending: the smallest that `fraction` of them don't exceed.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        return sorted[min(sorted.count - 1, max(0, rank - 1))]
    }

    static func p95(_ values: [Double]) -> Int { seconds(percentile(values.sorted(), 0.95)) }

    static func seconds(_ value: Double) -> Int { Int(value.rounded()) }

    /// `part` of `whole` in percent with one decimal; nil when there is nothing to divide.
    static func rate(_ part: Int, of whole: Int) -> Double? {
        guard whole > 0 else { return nil }
        return (Double(part) / Double(whole) * 1000).rounded() / 10
    }

    /// A time as the APIs give it: ISO 8601, with or without fractions of a second.
    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return ToolPeriod.date(text)
    }

    /// Seconds from one time to another; nil when either is missing or the second comes first.
    static func span(_ from: Any?, _ to: Any?) -> Double? {
        guard let start = date(from), let end = date(to), end >= start else { return nil }
        return end.timeIntervalSince(start)
    }

    /// The period of the same length just before: what `ci_stats` compares with.
    static func previous(_ period: ToolPeriod) -> ToolPeriod {
        ToolPeriod(start: period.start.addingTimeInterval(-period.duration), end: period.start)
    }

    /// Now against before, as the number that changed, signed: `+3`, `-12.5`.
    static func change(_ now: Double?, _ before: Double?) -> Double? {
        guard let now, let before else { return nil }
        return ((now - before) * 10).rounded() / 10
    }
}
