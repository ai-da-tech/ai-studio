/// Bound the initial layout of a chat by both text size and number of turns.
/// A single large answer is always shown in full.
public enum ChatHistoryPage {
    public static func count<C: BidirectionalCollection>(_ turns: C, weight: (C.Element) -> Int) -> Int {
        var remaining = 24_000
        var count = 0
        for turn in turns.reversed().prefix(12) {
            let size = weight(turn)
            if count > 0 && size > remaining { break }
            remaining -= size
            count += 1
        }
        return count
    }
}
