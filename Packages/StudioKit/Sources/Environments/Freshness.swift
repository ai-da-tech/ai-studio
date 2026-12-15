/// Numbers reads so only the newest one's answer is shown: reads of a page's state end in any order, and an older
/// one ending last showed what was no longer picked — another repository, another branch's log, a file's earlier
/// diff (@architect, 2026-12-15). Each read takes a ticket when it begins and shows its answer only while the ticket
/// is still the latest; `invalidate` drops every read under way, as another host does.
public struct Freshness: Sendable, Equatable {
    public private(set) var latest = 0

    public init() {}

    /// A new read's ticket: every earlier one is out of date from now on.
    public mutating func begin() -> Int {
        latest += 1
        return latest
    }

    public func isLatest(_ ticket: Int) -> Bool { ticket == latest }

    /// Makes every read under way out of date without beginning one.
    public mutating func invalidate() { latest += 1 }
}
