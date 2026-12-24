import AppKit

enum LineCommand: String {
    case duplicate, delete, up, down, above, below, toggleCase

    struct Edit {
        let range: NSRange
        let replacement: String
        let selection: NSRange
    }

    /// AppKit ranges are UTF-16. Keep the final separator outside a swap so
    /// moving the last line works even when the file has no trailing newline.
    func edit(_ text: NSString, selection: NSRange) -> Edit? {
        guard selection.location <= text.length, selection.length <= text.length - selection.location else { return nil }
        func range(_ from: Int, _ to: Int) -> NSRange { NSRange(location: from, length: to - from) }
        func slice(_ from: Int, _ to: Int) -> String { text.substring(with: range(from, to)) }
        func line(_ span: NSRange) -> (start: Int, body: Int, end: Int) {
            var start = 0, end = 0, body = 0
            text.getLineStart(&start, end: &end, contentsEnd: &body, for: span)
            return (start, body, end)
        }
        let block = line(selection)
        let (start, body, end) = block
        func insert(_ string: String, at index: Int, cursor: Int, length: Int = 0) -> Edit {
            Edit(range: range(index, index), replacement: string, selection: NSRange(location: cursor, length: length))
        }
        func previous() -> (start: Int, body: Int, end: Int) { line(range(start - 1, start)) }
        func newline() -> String {
            if body < end { return slice(body, end) }
            if start > 0 { return slice(previous().body, start) }
            let first = line(range(0, 0))
            return first.body < first.end ? slice(first.body, first.end) : "\n"
        }
        switch self {
        case .toggleCase:
            let original = text.substring(with: selection)
            let changed = original == original.uppercased() ? original.lowercased() : original.uppercased()
            guard changed != original else { return nil }
            return Edit(range: selection, replacement: changed,
                        selection: NSRange(location: selection.location, length: changed.utf16.count))
        case .duplicate:
            if selection.length > 0 {
                return insert(text.substring(with: selection), at: selection.upperBound,
                              cursor: selection.upperBound, length: selection.length)
            }
            let copy = newline() + slice(start, body)
            return insert(copy, at: body, cursor: selection.location + copy.utf16.count)
        case .delete:
            let from = body == end && start > 0 ? previous().body : start
            guard from < end else { return nil }
            return Edit(range: range(from, end), replacement: "", selection: range(from, from))
        case .above, .below:
            let anchor = self == .above ? start : line(range(body, body)).start
            var i = anchor
            while i < body && (text.character(at: i) == 32 || text.character(at: i) == 9) { i += 1 }
            let indent = slice(anchor, i)
            if self == .above { return insert(indent + newline(), at: start, cursor: i) }
            let addition = newline() + indent
            return insert(addition, at: body, cursor: body + addition.utf16.count)
        case .up, .down:
            let span: NSRange, replacement: String, shift: Int, trailing: Int
            if self == .up {
                guard start > 0 else { return nil }
                let prev = previous()
                span = range(prev.start, body)
                replacement = slice(start, body) + slice(prev.body, start) + slice(prev.start, prev.body)
                shift = prev.start - start
                trailing = start - prev.body
            } else {
                guard body < end else { return nil }
                let next = line(range(end, end))
                span = range(start, next.body)
                replacement = slice(end, next.body) + slice(body, end) + slice(start, body)
                shift = next.body - body
                trailing = next.end - next.body
            }
            let limit = selection.upperBound == end && body < end ? body + trailing : selection.upperBound
            return Edit(range: span, replacement: replacement, selection: range(selection.location + shift, limit + shift))
        }
    }
}
