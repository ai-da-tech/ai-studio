import Foundation

/// A built-in server's answer as the agent reads it. Each token of it is sent again on every step after — a 30 KB
/// find early in a task was read back a hundred times (the user, 2026-12-14: tokens spent) — so JSON goes without
/// indentation, and an answer past `limit` characters has its long values shortened, then its tail left out, with
/// a word on how to ask for less. An answer within the limit stays whole: asking for one long field still gets it.
public enum ToolOutput {
    /// About 4,000 to 6,000 tokens.
    public static let limit = 16_000

    /// How much of a long value stays when the answer is too long.
    static let longValue = 1_000

    /// The answer as text: a string as it is, anything else as JSON on one line.
    public static func text(_ answer: Any, limit: Int = limit) throws -> String {
        if let answer = answer as? String { return capped(answer, limit: limit) }
        let whole = try json(answer)
        guard whole.count > limit else { return whole }
        return capped(try json(shortened(answer)), limit: limit, total: whole.count)
    }

    static func json(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: tidy(value), options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
    }

    /// The value with its fractions written as they read: JSONSerialization writes a double's every digit, 97.7 as
    /// 97.700000000000003 — longer, and an agent may quote it so.
    static func tidy(_ value: Any) -> Any {
        switch value {
        case let array as [Any]: return array.map(tidy)
        case let object as [String: Any]: return object.mapValues(tidy)
        case let number as NSNumber where !(number is NSDecimalNumber):
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), ["d", "f"].contains(String(cString: number.objCType)) else { return number }
            let double = number.doubleValue
            guard double.isFinite, double != double.rounded() else { return number }
            return NSDecimalNumber(string: "\(double)", locale: Locale(identifier: "en_US_POSIX"))
        default: return value
        }
    }

    /// The value with its long strings cut to `longValue` characters.
    static func shortened(_ value: Any) -> Any {
        switch value {
        case let text as String: return short(text)
        case let array as [Any]: return array.map(shortened)
        case let object as [String: Any]: return object.mapValues(shortened)
        default: return value
        }
    }

    static func short(_ text: String) -> String {
        guard text.count > longValue else { return text }
        return String(text.prefix(longValue)) + " … [\(text.count - longValue) more characters]"
    }

    /// Text within `limit`: when longer, its long lines (a document's long field, as mongosh writes it) are cut
    /// first, then whatever is still past the limit is left out at a line's end. `total` is the answer's size before.
    static func capped(_ text: String, limit: Int = limit, total: Int? = nil) -> String {
        let total = total ?? text.count
        guard text.count > limit else { return text }
        var text = text
        if text.contains("\n") {
            text = text.split(separator: "\n", omittingEmptySubsequences: false).map { short(String($0)) }.joined(separator: "\n")
        }
        let note = "[AI Studio shortened this answer of \(total) characters to keep the conversation small. "
            + "Ask for less to see the rest: a filter, a projection or fewer fields, a smaller limit or a later page.]"
        guard text.count > limit else { return text + "\n" + note }
        var kept = text.prefix(limit)
        if let end = kept.lastIndex(of: "\n"), kept.distance(from: kept.startIndex, to: end) > limit / 2 { kept = kept[..<end] }
        return String(kept) + "\n… " + note
    }
}
