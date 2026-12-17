import Foundation
import MCP

/// How the databases' status, slow-query and error tools write their answers: numbers rounded, times in ISO 8601,
/// nothing for what isn't known, long statements cut to one line, lists capped with a word on what was left out.
enum HealthShape {
    /// A row of a server's view by lowercased column name; NULLs are missing.
    typealias Row = [String: String]

    static func number(_ text: String?) -> Double? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        return Double(text)
    }

    /// Whole above 100, one decimal above 1, two below; whole numbers as integers.
    static func round(_ value: Double?) -> Any? {
        guard let value, value.isFinite else { return nil }
        let places: Double = abs(value) >= 100 ? 1 : abs(value) >= 1 ? 10 : 100
        let rounded = (value * places).rounded() / places
        if rounded == rounded.rounded(), abs(rounded) < 9e15 { return Int64(rounded) }
        return rounded
    }

    static func round(_ text: String?) -> Any? { round(number(text)) }

    /// A share as a percentage with one decimal.
    static func percent(_ part: Double?, of whole: Double?) -> Any? {
        guard let part, let whole, whole > 0 else { return nil }
        return round(part / whole * 100)
    }

    /// One line, at most `length` characters.
    static func cut(_ text: String?, _ length: Int = 300) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > length ? String(line.prefix(length)) + "…" : line
    }

    /// Seconds since 1970 as ISO 8601.
    static func time(_ epoch: Double?) -> String? {
        guard let epoch, epoch > 0 else { return nil }
        return ToolPeriod.iso(Date(timeIntervalSince1970: epoch))
    }

    static func time(_ text: String?) -> String? { time(number(text)) }

    /// An object without its missing values and empty texts.
    static func object(_ pairs: KeyValuePairs<String, Any?>) -> [String: Any] {
        var object: [String: Any] = [:]
        for (key, value) in pairs {
            guard let value else { continue }
            if value is NSNull { continue }
            if let text = value as? String, text.isEmpty { continue }
            object[key] = value
        }
        return object
    }

    /// The first `limit` of a list; how many more there were goes into the notes.
    static func capped<T>(_ list: [T], _ limit: Int, _ what: String, _ notes: inout [String]) -> [T] {
        guard list.count > limit else { return list }
        notes.append("\(list.count - limit) more \(what) left out; ask for a larger limit or a shorter period.")
        return Array(list.prefix(limit))
    }

    /// A statement or message with its numbers and quoted values replaced, so the same one with other values is
    /// counted together.
    static func normalized(_ text: String) -> String {
        var text = cut(text, 2000) ?? ""
        text = text.replacingOccurrences(of: #"'(?:[^']|'')*'"#, with: "?", options: .regularExpression)
        text = text.replacingOccurrences(of: #""(?:[^"\\]|\\.)*""#, with: "?", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\b0x[0-9a-fA-F]+\b"#, with: "?", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\$\d+"#, with: "?", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\b\d+(?:\.\d+)?\b"#, with: "?", options: .regularExpression)
        return text
    }

    /// The common arguments of the period tools: the least duration, how many, by what.
    struct Options {
        var minMS: Double
        var limit: Int
        var order: String
    }

    static let orders = ["total", "mean", "max", "calls"]

    static func options(_ arguments: [String: Value], minMS: Double, limit: Int = 20) throws -> Options {
        let order = arguments["order"]?.stringValue?.lowercased() ?? "total"
        guard orders.contains(order) else { throw KafkaTools.Problem("order is one of \(orders.joined(separator: ", ")).") }
        return Options(minMS: max(0, double(arguments["min_ms"]) ?? minMS), limit: min(100, max(1, Int(double(arguments["limit"]) ?? Double(limit)))),
                       order: order)
    }

    static func double(_ value: Value?) -> Double? {
        value?.doubleValue ?? value?.intValue.map(Double.init) ?? value?.stringValue.flatMap { Double($0) }
    }
}
