import Foundation

/// An LSP snippet made plain text: `$1`, `${1:name}`, `${1|a,b|}` and `$0` become their text — a choice its first
/// option, a variable nothing — and the place to put the cursor: the first stop's text selected, else `$0`, else
/// the end. Escaped `\$`, `\}` and `\\` stay as characters.
public enum Snippet {
    public static func expand(_ snippet: String) -> (text: String, selection: NSRange) {
        let expanded = places(snippet)
        return (expanded.text, expanded.stops[0])
    }

    /// The text and its places in the order Tab visits them — `$1`, `$2`… then `$0`, else the end — as UTF-16
    /// ranges of the text.
    public static func places(_ snippet: String, expandVariables: Bool = true) -> (text: String, stops: [NSRange]) {
        let result = linked(snippet, expandVariables: expandVariables)
        return (result.text, result.groups.map { $0[0] })
    }

    static func linked(_ snippet: String, expandVariables: Bool = true, variables: [String: String] = [:]) -> (text: String, groups: [[NSRange]], transforms: [SnippetTransform], choices: [Int: [String]]) {
        var parser = Parser(characters: Array(snippet), expandVariables: expandVariables)
        parser.variables = variables
        let text = parser.parse(until: nil)
        let length = (text as NSString).length
        var stops = parser.stops.filter { $0.key > 0 }.sorted { $0.key < $1.key }.map(\.value)
        stops.append([parser.stops[0]?.first ?? NSRange(location: length, length: 0)])
        let keys = parser.stops.keys.filter { $0 > 0 }.sorted()
        let transforms = parser.transforms.compactMap { item -> SnippetTransform? in
            guard let field = keys.firstIndex(of: item.field) else { return nil }
            var item = item
            item.field = field
            return item
        }
        var choices: [Int: [String]] = [:]
        for (index, key) in keys.enumerated() { choices[index] = parser.choices[key] }
        return (text, stops, transforms, choices)
    }

    private struct Parser {
        let characters: [Character]
        var index = 0
        /// All occurrences of each stop, in UTF-16 offsets of the text made so far.
        var stops: [Int: [NSRange]] = [:]
        var transforms: [SnippetTransform] = []
        var choices: [Int: [String]] = [:]
        var variables: [String: String] = [:]
        var output = ""
        var depth = 0

        let expandVariables: Bool

        init(characters: [Character], expandVariables: Bool) {
            self.characters = characters
            self.expandVariables = expandVariables
        }

        var offset: Int { (output as NSString).length }

        /// Reads until the closing character (`}` inside a placeholder), adding to `output`; gives what it added.
        mutating func parse(until end: Character?) -> String {
            guard depth < 64 else {
                output += String(characters[index...])
                index = characters.count
                return ""
            }
            depth += 1
            defer { depth -= 1 }
            let start = output
            while index < characters.count {
                let character = characters[index]
                if let end, character == end {
                    index += 1
                    break
                }
                if character == "\\", index + 1 < characters.count, "$}\\,|".contains(characters[index + 1]) {
                    output.append(characters[index + 1])
                    index += 2
                    continue
                }
                if character == "$" {
                    index += 1
                    dollar()
                    continue
                }
                output.append(character)
                index += 1
            }
            return String(output.dropFirst(start.count))
        }

        mutating func number() -> Int? {
            var digits = ""
            while index < characters.count, characters[index].isNumber {
                digits.append(characters[index])
                index += 1
            }
            guard let value = Int(digits) else {
                index -= digits.count
                return nil
            }
            return value
        }

        mutating func dollar() {
            guard index < characters.count else {
                output.append("$")
                return
            }
            if let stop = number() {
                record(stop, NSRange(location: offset, length: 0))
                return
            }
            if !variables.isEmpty, characters[index].isLetter || characters[index] == "{" {
                let braced = characters[index] == "{"
                let begin = index + (braced ? 1 : 0)
                var end = begin
                while end < characters.count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" { end += 1 }
                if let value = variables[String(characters[begin..<end])] {
                    if !braced || (end < characters.count && characters[end] == "}") {
                        output += value
                        index = end + (braced ? 1 : 0)
                        return
                    }
                    if let (transform, next) = SnippetTransform.parse(characters, from: end, field: 0) {
                        output += transform.apply(value)
                        index = next
                        return
                    }
                    if end < characters.count, characters[end] == ":" {
                        index = end + 1
                        if value.isEmpty { _ = parse(until: "}") }
                        else {
                            var depth = 1
                            while index < characters.count, depth > 0 {
                                if characters[index] == "{" { depth += 1 }
                                if characters[index] == "}" { depth -= 1 }
                                index += 1
                            }
                            output += value
                        }
                        return
                    }
                }
            }
            if !expandVariables, !(characters[index] == "{" && index + 1 < characters.count && characters[index + 1].isNumber) {
                output.append("$")
                return
            }
            if characters[index] == "{" {
                index += 1
                let begin = offset
                if let stop = number() {
                    if let (raw, next) = SnippetTransform.parse(characters, from: index, field: stop) {
                        var transform = raw
                        let value = stops[stop]?.first.map { (output as NSString).substring(with: $0) } ?? ""
                        output += transform.apply(value)
                        transform.range = NSRange(location: begin, length: offset - begin)
                        transforms.append(transform)
                        index = next
                        return
                    }
                    if index < characters.count, characters[index] == ":" {
                        index += 1
                        _ = parse(until: "}")
                    } else if index < characters.count, characters[index] == "|" {
                        index += 1
                        var options = [""]
                        while index < characters.count {
                            let char = characters[index]
                            index += 1
                            if char == "|", index < characters.count, characters[index] == "}" {
                                index += 1
                                break
                            }
                            if char == "," { options.append(""); continue }
                            if char == "\\", index < characters.count {
                                options[options.count - 1].append(characters[index])
                                index += 1
                            } else { options[options.count - 1].append(char) }
                        }
                        choices[stop] = options
                        output += options[0]
                    } else {
                        while index < characters.count, characters[index] != "}" { index += 1 }
                        index += 1
                    }
                    record(stop, NSRange(location: begin, length: offset - begin))
                } else {
                    // A variable: `${TM_FILENAME}`, `${name:default}` — its default, if it has one.
                    while index < characters.count, characters[index].isLetter || characters[index].isNumber || characters[index] == "_" { index += 1 }
                    if index < characters.count, characters[index] == ":" {
                        index += 1
                        _ = parse(until: "}")
                    } else {
                        while index < characters.count, characters[index] != "}" { index += 1 }
                        index += 1
                    }
                }
                return
            }
            // `$NAME`: a variable, empty.
            if characters[index].isLetter || characters[index] == "_" {
                while index < characters.count, characters[index].isLetter || characters[index].isNumber || characters[index] == "_" { index += 1 }
                return
            }
            output.append("$")
        }

        mutating func record(_ stop: Int, _ range: NSRange) {
            var place = range
            if stop > 0, let first = stops[stop]?.first, first.upperBound <= range.location {
                let value = (output as NSString).substring(with: first)
                output = (output as NSString).substring(to: range.location) + value
                place.length = first.length
            }
            stops[stop, default: []].append(place)
        }
    }
}
