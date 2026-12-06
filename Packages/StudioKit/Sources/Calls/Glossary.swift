import Foundation

/// The words of the user's calls that speech recognition doesn't know — names, products, jargon — written one a
/// line. The terms are given to the analyzer, which then hears them more readily; a line can also say how a term
/// comes out wrong (`Kubernetes: кубер нетис, кубернетис`), and those are put right in what was heard.
public struct Glossary: Sendable, Equatable {
    public let terms: [String]
    /// What is heard wrong, longest first, with the term it should be.
    let corrections: [(heard: String, term: String)]

    public static func == (a: Glossary, b: Glossary) -> Bool {
        a.terms == b.terms && a.corrections.elementsEqual(b.corrections) { $0.heard == $1.heard && $0.term == $1.term }
    }

    public init(_ text: String) {
        var terms: [String] = []
        var corrections: [(String, String)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let term = parts.first, !term.isEmpty else { continue }
            if !terms.contains(term) { terms.append(term) }
            guard parts.count == 2 else { continue }
            for heard in parts[1].split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !heard.isEmpty && heard != term {
                corrections.append((heard, term))
            }
        }
        self.terms = terms
        self.corrections = corrections.sorted { $0.0.count > $1.0.count }
    }

    public var isEmpty: Bool { terms.isEmpty }

    /// What was heard with the glossary's corrections made: whole words only, in any case.
    public func apply(to text: String) -> String {
        var text = text
        for correction in corrections {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: correction.heard) + "(?![\\p{L}\\p{N}])"
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            text = expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                       withTemplate: NSRegularExpression.escapedTemplate(for: correction.term))
        }
        return text
    }
}
