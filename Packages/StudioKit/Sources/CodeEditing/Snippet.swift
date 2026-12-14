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
    public static func places(_ snippet: String) -> (text: String, stops: [NSRange]) {
        var parser = Parser(characters: Array(snippet))
        let text = parser.parse(until: nil)
        let length = (text as NSString).length
        var stops = parser.stops.filter { $0.key > 0 }.sorted { $0.key < $1.key }.map(\.value)
        stops.append(parser.stops[0] ?? NSRange(location: length, length: 0))
        return (text, stops)
    }

    private struct Parser {
        let characters: [Character]
        var index = 0
        /// Each stop's first place, in UTF-16 offsets of the text made so far.
        var stops: [Int: NSRange] = [:]
        var output = ""

        init(characters: [Character]) { self.characters = characters }

        var offset: Int { (output as NSString).length }

        /// Reads until the closing character (`}` inside a placeholder), adding to `output`; gives what it added.
        mutating func parse(until end: Character?) -> String {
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
            return Int(digits)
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
            if characters[index] == "{" {
                index += 1
                let begin = offset
                if let stop = number() {
                    if index < characters.count, characters[index] == ":" {
                        index += 1
                        _ = parse(until: "}")
                    } else if index < characters.count, characters[index] == "|" {
                        index += 1
                        var choice = ""
                        while index < characters.count, characters[index] != "|", characters[index] != "," {
                            choice.append(characters[index])
                            index += 1
                        }
                        output += choice
                        while index < characters.count, characters[index] != "}" { index += 1 }
                        index += 1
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
            if stops[stop] == nil { stops[stop] = range }
        }
    }
}
