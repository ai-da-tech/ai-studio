import Foundation

/// When a long conversation moves to a new session: the agent's setting ("Start a new session after N tokens")
/// against the size of the conversation its last turn left.
public enum SessionHandover {
    /// The conversation's size when it is over the limit and the new session should start, else nil. Off at a limit
    /// of 0 or less; not after a turn that was stopped or over its budget (it goes on where it was), while a session
    /// is waiting to be taken up again, or when the size isn't known.
    public static func exceeded(limit: Int, context: Int?, lastFinish: String?, resuming: Bool = false) -> Int? {
        guard limit > 0, lastFinish == "end_turn", !resuming, let context, context > limit else { return nil }
        return context
    }
}
