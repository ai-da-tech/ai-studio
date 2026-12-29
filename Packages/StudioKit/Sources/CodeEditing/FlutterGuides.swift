import Foundation

/// Multiline constructor calls in Dart. Keep the opening line so the view can
/// measure indentation with the current tab width, even when scrolled offscreen.
public enum FlutterGuides {
    public struct Span: Equatable, Sendable {
        public let start: Int
        public let end: Int
    }

    public static func spans(in text: String) -> [Span] {
        let source = text as NSString
        let pattern = #"//[^\r\n]*|/\*[\s\S]*?(?:\*/|$)|'{3}[\s\S]*?'{3}|"{3}[\s\S]*?"{3}|'(?:\\.|[^'\\\r\n])*'|"(?:\\.|[^"\\\r\n])*"|\b[A-Z]\w*(?:<[^()\r\n]*>)?(?:\.\w+)?\s*\(|[()]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var stack: [Int?] = []
        var result: [Span] = []
        var line = 0, offset = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let index = match.range.location
            while offset < index {
                if source.character(at: offset) == 10 { line += 1 }
                offset += 1
            }
            switch source.character(at: index) {
            case 40: stack.append(nil)
            case 41:
                if let entry = stack.popLast(), let start = entry, start < line {
                    result.append(Span(start: start, end: line))
                }
            case 65...90: stack.append(line)
            default: break
            }
        }
        return result
    }
}
