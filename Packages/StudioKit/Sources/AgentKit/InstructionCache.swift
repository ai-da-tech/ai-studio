/// One conversation owns one cache. Exact UTF-8 comparison matters for provider
/// prefix caches and for paths that compare equal after Unicode normalization.
public struct InstructionCache: Sendable {
    private var parts: [String] = []
    private var value = ""

    public init() {}

    public mutating func assemble(_ sections: [String?]) -> String {
        let next = sections.compactMap { $0 }
        if !parts.elementsEqual(next, by: { $0.utf8.elementsEqual($1.utf8) }) {
            parts = next
            value = next.joined(separator: "\n\n")
        }
        return value
    }
}
