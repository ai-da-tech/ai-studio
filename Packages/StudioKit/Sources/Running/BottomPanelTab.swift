public enum BottomPanelTab: Hashable, Sendable {
    case run, debug, terminal

    /// Only used when reopening the panel, never while reading a finished session's output.
    public static func opening(previous: Self?, running: Bool, debugging: Bool) -> Self {
        if running && (!debugging || previous == .run) { return .run }
        return debugging ? .debug : .terminal
    }

    public static func active<ID: Equatable>(selected: ID?, live: [ID]) -> ID? {
        if let selected, live.contains(selected) { return selected }
        return live.last
    }
}
