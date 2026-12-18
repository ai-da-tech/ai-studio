import Foundation

/// A snapshot stays identifiable while it travels from the server to the main actor.
public struct DiagnosticReport: Sendable {
    public let path: String
    public let revision: UUID
    public let items: [LSPDiagnostic]
}

struct DiagnosticDocument {
    let version: Int
    let revision: UUID
    let text: String
    private var lengths: [Int]?

    init(version: Int, revision: UUID, text: String) {
        self.version = version
        self.revision = revision
        self.text = text
    }

    /// A push without a version is legal. Reject impossible positions instead of pinning them
    /// to the last line of a shorter document. Columns count UTF-16 units, excluding line breaks.
    mutating func report(path: String, version reported: Int?, items: [LSPDiagnostic]) -> DiagnosticReport? {
        guard reported == nil || reported == version else { return nil }
        if !items.isEmpty, lengths == nil {
            var lines = [0]
            var cr = false
            for unit in text.utf16 {
                if unit == 13 || unit == 10 {
                    if unit != 10 || !cr { lines.append(0) }
                } else {
                    lines[lines.count - 1] += 1
                }
                cr = unit == 13
            }
            lengths = lines
        }
        let lines = lengths ?? []
        let valid = items.compactMap { item -> LSPDiagnostic? in
            var start = item.range.start
            let end = item.range.end
            guard lines.indices.contains(start.line), lines.indices.contains(end.line),
                  start.character >= 0, end.character >= 0,
                  (start.line, start.character) <= (end.line, end.character) else { return nil }
            if start.character > lines[start.line] {
                // gopls can place a missing selector immediately after the newline.
                guard reported != nil, start == end, start.character == lines[start.line] + 1,
                      start.line + 1 < lines.count else { return nil }
                start = LSPPosition(line: start.line, character: lines[start.line])
            }
            guard end.character > lines[end.line] else { return item }
            let clipped = LSPPosition(line: end.line, character: lines[end.line])
            return LSPDiagnostic(range: LSPRange(start: start, end: clipped), severity: item.severity,
                                 message: item.message, source: item.source, code: item.code)
        }
        return DiagnosticReport(path: path, revision: revision, items: valid)
    }
}
