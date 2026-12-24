/// Bounded UTF-8 output. A changed generation tells the text view to replace its old prefix.
public struct DebugConsoleBuffer: Sendable {
    public private(set) var text = ""
    public private(set) var resets = 0
    private let limit: Int

    public init(limit: Int = 500_000) {
        self.limit = max(8, limit)
    }

    public mutating func append(_ chunk: String, replacing: Bool = false) {
        if replacing {
            text = ""
            resets += 1
        }
        if chunk.utf8.count > limit {
            text = Self.tail(chunk, bytes: limit / 2)
            resets += 1
        } else {
            text.append(chunk)
            if text.utf8.count > limit {
                text = Self.tail(text, bytes: limit / 2)
                resets += 1
            }
        }
    }

    private static func tail(_ text: String, bytes: Int) -> String {
        let suffix = text.utf8.suffix(bytes).drop(while: { $0 & 0xC0 == 0x80 })
        return String(decoding: suffix, as: UTF8.self)
    }
}
