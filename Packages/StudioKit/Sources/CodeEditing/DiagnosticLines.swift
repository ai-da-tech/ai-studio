import Foundation

/// Index only the requested UTF-16 lines in a single pass, even for unordered reports.
struct DiagnosticLines {
    private var bounds: [Int: Range<Int>] = [:]

    init(_ text: String, problems: [EditorProblem]) {
        var wanted = Set<Int>()
        for problem in problems {
            wanted.insert(problem.start.line)
            wanted.insert(problem.end.line)
        }
        guard !wanted.isEmpty else { return }
        var line = 0, start = 0, offset = 0
        var afterCR = false
        for unit in text.utf16 {
            if unit == 10 && afterCR {
                start = offset + 1
            } else if unit == 13 || unit == 10 {
                if wanted.remove(line) != nil {
                    bounds[line] = start..<offset
                    if wanted.isEmpty { return }
                }
                line += 1
                start = offset + 1
            }
            afterCR = unit == 13
            offset += 1
        }
        if wanted.contains(line) { bounds[line] = start..<offset }
    }

    func range(for problem: EditorProblem) -> NSRange? {
        guard let first = bounds[problem.start.line], let last = bounds[problem.end.line],
              (0...first.count).contains(problem.start.character),
              (0...last.count).contains(problem.end.character) else { return nil }
        let start = first.lowerBound + problem.start.character
        let end = last.lowerBound + problem.end.character
        guard end >= start else { return nil }
        return NSRange(location: start, length: end - start)
    }
}
