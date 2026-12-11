import Foundation

/// Colours for mongosh text — a document being edited, a filter, a pipeline — by what each part is, so the editors
/// paint a value as the documents view does: a string as a string, `ObjectId('…')` as an id, `ISODate('…')` as a
/// date, wherever it shows.
public enum MongoSyntax {
    public enum Role: Sendable, Equatable {
        /// A field's name; `$`-names (`$match`, `$gt`) are operators.
        case key, `operator`
        case value(BSONValue.Kind)
        case comment
    }

    public struct Token: Sendable, Equatable {
        /// UTF-16 offsets, for NSTextStorage.
        public let range: NSRange
        public let role: Role
    }

    /// Constructors mongosh writes typed values with, and the kind each makes.
    static let constructors: [String: BSONValue.Kind] = [
        "ObjectId": .objectId, "ISODate": .date, "Date": .date, "Timestamp": .timestamp,
        "NumberLong": .int64, "NumberInt": .int32, "NumberDecimal": .decimal, "Decimal128": .decimal, "Long": .int64, "Int32": .int32, "Double": .double,
        "BinData": .binary, "UUID": .binary, "HexData": .binary, "RegExp": .regex, "MinKey": .other, "MaxKey": .other,
    ]

    public static func tokens(in text: String) -> [Token] {
        let units = Array(text.utf16)
        var tokens: [Token] = []
        var i = 0
        func at(_ k: Int) -> UInt16 { k < units.count ? units[k] : 0 }
        func isIdentStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 }
        func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }
        func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
        /// After a name: is a `:` next (past spaces), making it a key?
        func colonAfter(_ k: Int) -> Bool {
            var k = k
            while k < units.count, units[k] == 32 || units[k] == 9 { k += 1 }
            return at(k) == 58
        }
        /// The end of a string that starts at `k` with its quote.
        func stringEnd(_ k: Int) -> Int {
            let quote = units[k]
            var k = k + 1
            while k < units.count, units[k] != quote, units[k] != 10 {
                k += units[k] == 92 ? 2 : 1
            }
            return min(k + 1, units.count)
        }
        /// The end of a call's parentheses starting at `k` (`(`), strings inside skipped.
        func callEnd(_ k: Int) -> Int {
            var depth = 0
            var k = k
            while k < units.count {
                let c = units[k]
                if c == 34 || c == 39 { k = stringEnd(k); continue }
                if c == 40 { depth += 1 } else if c == 41 { depth -= 1; if depth == 0 { return k + 1 } }
                if c == 10 && depth == 0 { return k }
                k += 1
            }
            return k
        }
        while i < units.count {
            let c = units[i]
            if c == 47, at(i + 1) == 47 {
                var end = i
                while end < units.count, units[end] != 10 { end += 1 }
                tokens.append(Token(range: NSRange(location: i, length: end - i), role: .comment))
                i = end
            } else if c == 47, at(i + 1) == 42 {
                var end = i + 2
                while end < units.count, !(units[end] == 42 && at(end + 1) == 47) { end += 1 }
                end = min(end + 2, units.count)
                tokens.append(Token(range: NSRange(location: i, length: end - i), role: .comment))
                i = end
            } else if c == 34 || c == 39 {
                let end = stringEnd(i)
                let range = NSRange(location: i, length: end - i)
                if colonAfter(end) {
                    let first = at(i + 1)
                    tokens.append(Token(range: range, role: first == 36 ? .operator : .key))
                } else {
                    tokens.append(Token(range: range, role: .value(.string)))
                }
                i = end
            } else if isDigit(c) || (c == 45 && isDigit(at(i + 1)) ) || (c == 46 && isDigit(at(i + 1))) {
                var end = i + 1
                while end < units.count, isIdent(units[end]) || units[end] == 46 || ((units[end] == 43 || units[end] == 45) && (units[end - 1] == 101 || units[end - 1] == 69)) {
                    end += 1
                }
                let isDouble = units[i..<end].contains(46)
                tokens.append(Token(range: NSRange(location: i, length: end - i), role: .value(isDouble ? .double : .int32)))
                i = end
            } else if isIdentStart(c) {
                var end = i + 1
                while end < units.count, isIdent(units[end]) { end += 1 }
                let word = String(utf16CodeUnits: Array(units[i..<end]), count: end - i)
                if colonAfter(end) {
                    tokens.append(Token(range: NSRange(location: i, length: end - i), role: c == 36 ? .operator : .key))
                    i = end
                    continue
                }
                switch word {
                case "true", "false":
                    tokens.append(Token(range: NSRange(location: i, length: end - i), role: .value(.bool)))
                case "null", "undefined":
                    tokens.append(Token(range: NSRange(location: i, length: end - i), role: .value(.null)))
                case "new":
                    // `new Date(…)`: the call that follows colours itself.
                    break
                default:
                    var open = end
                    while open < units.count, units[open] == 32 { open += 1 }
                    if let kind = constructors[word], at(open) == 40 {
                        let close = callEnd(open)
                        var start = i
                        // Take `new ` in with the call.
                        if start >= 4, String(utf16CodeUnits: Array(units[(start - 4)..<start]), count: 4) == "new " { start -= 4 }
                        tokens.append(Token(range: NSRange(location: start, length: close - start), role: .value(kind)))
                        i = close
                        continue
                    } else if c == 36 {
                        // A `$field` reference inside a stage reads as a string would.
                        tokens.append(Token(range: NSRange(location: i, length: end - i), role: .value(.string)))
                    }
                }
                i = end
            } else {
                i += 1
            }
        }
        return tokens
    }
}
