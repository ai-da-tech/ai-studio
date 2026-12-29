import Foundation

/// A Flutter Color(0xAARRGGBB) argument. Only the eight hex digits are replaced.
public struct FlutterColor: Sendable {
    public let digits: NSRange
    public let argb: UInt32

    private static let pattern = try? NSRegularExpression(pattern: #"\bColor\s*\(\s*0[xX]([a-fA-F0-9]{8})\s*\)"#)

    static func previews(in line: String) -> [(range: NSRange, argb: UInt32)] {
        let text = line as NSString
        return pattern?.matches(in: line, range: NSRange(location: 0, length: text.length)).compactMap { match in
            guard let value = UInt32(text.substring(with: match.range(at: 1)), radix: 16) else { return nil }
            return (match.range(at: 1), value)
        } ?? []
    }

    @MainActor public static func at(line: Int, column: Int, in source: String) -> FlutterColor? {
        let text = source as NSString
        let offset = EditorLanguage.offset(of: (line, column), in: text)
        let range = text.lineRange(for: NSRange(location: offset, length: 0))
        guard range.length < 4096, let regex = pattern else { return nil }
        for match in regex.matches(in: source, range: range) where NSLocationInRange(offset, match.range) {
            let digits = match.range(at: 1)
            if let value = UInt32(text.substring(with: digits), radix: 16) { return FlutterColor(digits: digits, argb: value) }
        }
        return nil
    }
}
