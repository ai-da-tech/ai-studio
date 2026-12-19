import Foundation
import Environments

/// The bytes reviewed by the user must be the same ones replaced on the host.
public struct WorkspaceChange: Sendable, Identifiable {
    public let id: String
    public let before: String
    public let after: String
    public let diff: FileDiff

    public init?(path: String, text: String, edits: [LSPTextEdit]) {
        let result = LSPTextEdit.apply(edits, to: text)
        guard !text.utf8.elementsEqual(result.utf8) else { return nil }
        id = path
        before = text
        after = result
        diff = Self.changes(text, result)
    }

    public func matches(_ text: String) -> Bool { before.utf8.elementsEqual(text.utf8) }

    private static func changes(_ before: String, _ after: String) -> FileDiff {
        let original = before.components(separatedBy: "\n")
        let updated = after.components(separatedBy: "\n")
        var lines: [DiffLine] = []
        var old = 0, new = 0
        // Look ahead locally instead of computing a quadratic diff for a full-file replacement.
        func same(_ a: Int, _ b: Int) -> Bool {
            original.indices.contains(a) && updated.indices.contains(b) && original[a].utf8.elementsEqual(updated[b].utf8)
        }
        while old < original.count || new < updated.count {
            if same(old, new) {
                old += 1
                new += 1
                continue
            }
            let start = old, target = new
            var previous: [DiffLine] = [], next: [DiffLine] = []
            repeat {
                let skip = (1...8).first { same(old + $0, new) || same(old, new + $0) }
                let remove = skip.map { same(old + $0, new) } ?? true
                let insert = skip == nil || !remove
                if remove && old < original.count {
                    previous.append(DiffLine(kind: .removed, text: original[old], oldNumber: old + 1, newNumber: nil))
                    old += 1
                }
                if insert && new < updated.count {
                    next.append(DiffLine(kind: .added, text: updated[new], oldNumber: nil, newNumber: new + 1))
                    new += 1
                }
            } while (old < original.count || new < updated.count) && !same(old, new)
            lines.append(DiffLine(kind: .hunk, text: "@@ -\(start + 1),\(old - start) +\(target + 1),\(new - target) @@", oldNumber: nil, newNumber: nil))
            if start > 0 && target > 0 {
                lines.append(DiffLine(kind: .context, text: original[start - 1], oldNumber: start, newNumber: target))
            }
            lines += previous
            lines += next
            if same(old, new) {
                lines.append(DiffLine(kind: .context, text: original[old], oldNumber: old + 1, newNumber: new + 1))
            }
        }
        return FileDiff(lines: lines, isBinary: false)
    }
}
