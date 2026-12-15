import CoreGraphics
import Foundation

/// An element the user pointed at in the preview panel, for the agent: where it is on the page and what it is.
public struct ElementPick: Sendable, Equatable {
    /// A CSS selector that finds it alone on the page, as far as the page allowed.
    public var selector: String
    public var tag: String
    /// The start of its text, on one line.
    public var text: String
    /// The start of its HTML, on one line.
    public var html: String
    /// Where it was in the page's window, in CSS pixels.
    public var rect: CGRect

    /// The most of its text and of its HTML the message carries.
    public static let textLimit = 200
    public static let htmlLimit = 1_000

    public init(selector: String, tag: String, text: String, html: String, rect: CGRect) {
        self.selector = selector
        self.tag = tag.lowercased()
        self.text = Self.line(text, limit: Self.textLimit)
        self.html = Self.line(html, limit: Self.htmlLimit)
        self.rect = rect
    }

    /// From the picker's message — `{selector, tag, text, html, rect: {x, y, width, height}}`; nil without a selector.
    public init?(message body: Any) {
        guard let fields = body as? [String: Any], let selector = fields["selector"] as? String, !selector.isEmpty else { return nil }
        let rect = fields["rect"] as? [String: Any] ?? [:]
        func number(_ key: String) -> Double { (rect[key] as? NSNumber)?.doubleValue ?? 0 }
        self.init(selector: selector, tag: fields["tag"] as? String ?? "", text: fields["text"] as? String ?? "",
                  html: fields["html"] as? String ?? "", rect: CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height")))
    }

    /// The pick as it goes into the message: a short quoted block the user writes their request under.
    public func quote(page: URL?) -> String {
        var head = "Element"
        if !tag.isEmpty { head += " <\(tag)>" }
        if rect.width > 0, rect.height > 0 { head += " \(Int(rect.width.rounded()))×\(Int(rect.height.rounded()))" }
        if let page { head += " on \(page.absoluteString)" }
        var lines = ["> \(head)", "> Selector: `\(selector.replacingOccurrences(of: "`", with: "\\`"))`"]
        if !text.isEmpty { lines.append("> Text: “\(text)”") }
        if !html.isEmpty { lines.append("> HTML: `\(html.replacingOccurrences(of: "`", with: "'"))`") }
        return lines.joined(separator: "\n")
    }

    /// The message with `quote` added: after what is typed, a blank line between, and a new line to write on.
    public static func insert(_ quote: String, into draft: String) -> String {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return (typed.isEmpty ? "" : typed + "\n\n") + quote + "\n"
    }

    /// `text` on one line, its runs of spaces made one, cut at `limit` characters with an ellipsis.
    static func line(_ text: String, limit: Int) -> String {
        let single = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return single.count > limit ? String(single.prefix(limit)) + "…" : single
    }
}
