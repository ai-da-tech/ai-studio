import Foundation

/// What keeps a read-only call read-only beyond the database's own read-only transaction: a statement can end that
/// transaction and start one that writes (`BEGIN READ WRITE; DELETE …; COMMIT`), or switch the session back to
/// writing before the next statement of the same call. So a read-only call runs one statement, and none that
/// manages transactions or the session's settings. SQL Server has no read-only transaction at all — its calls run
/// in one that is rolled back — so there anything that could end it is refused too, in strings as well, as
/// dynamic SQL runs them, and procedures, which may commit.
public enum SQLGuard {
    /// Why a read-only call won't run `sql`, or nil when it may.
    public static func refusal(_ sql: String, engine: SQLConnection.Engine) -> String? {
        let statements = statements(sql, engine: engine)
        if engine != .mssql, statements.count > 1 {
            return "A read-only query runs one statement at a time."
        }
        if engine == .mssql {
            let text = withoutComments(sql, keepingStrings: true).uppercased()
            let pattern = #"\b(COMMIT|ROLLBACK|SAVE\s+TRAN\w*|BEGIN\s+(DISTRIBUTED\s+)?TRAN\w*|EXEC|EXECUTE|SP_EXECUTESQL|IMPLICIT_TRANSACTIONS)\b"#
            if let range = text.range(of: pattern, options: .regularExpression) {
                return "A read-only query can’t use \(String(text[range])): it could end the transaction that keeps it read-only."
            }
            return nil
        }
        guard let first = statements.first, let word = firstWord(first) else { return nil }
        let managing: Set<String> = ["BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "RELEASE", "XA", "PREPARE",
                                     "SET", "RESET", "LOCK", "UNLOCK", "HANDLER", "CHECKPOINT", "DISCARD"]
        if managing.contains(word) {
            return "A read-only query can’t run \(word): it manages the transaction or the session that keeps it read-only."
        }
        return nil
    }

    /// The statements of `sql`: split at semicolons outside strings, quoted names, comments and PostgreSQL's
    /// dollar quotes; those with nothing but comments and spaces are left out. Where the engines read the text
    /// differently it errs towards more statements, never fewer: a backslash escapes nothing, `#` starts no comment,
    /// dollar quotes are PostgreSQL's only, and MySQL's `/*! … */` is read as the statement it is.
    public static func statements(_ sql: String, engine: SQLConnection.Engine = .postgres) -> [String] {
        var result: [String] = []
        var current = ""
        let characters = Array(sql)
        var index = 0
        func flush() {
            if firstWord(current) != nil { result.append(current.trimmingCharacters(in: .whitespacesAndNewlines)) }
            current = ""
        }
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "-" && next == "-" {
                while index < characters.count, characters[index] != "\n" { current.append(characters[index]); index += 1 }
                continue
            }
            if character == "/" && next == "*", !(engine == .mysql && index + 2 < characters.count && characters[index + 2] == "!") {
                current.append("/*")
                index += 2
                while index < characters.count, !(characters[index] == "*" && index + 1 < characters.count && characters[index + 1] == "/") {
                    current.append(characters[index])
                    index += 1
                }
                if index < characters.count { current.append("*/"); index += 2 }
                continue
            }
            if character == "'" || character == "\"" || character == "`" {
                current.append(character)
                index += 1
                while index < characters.count {
                    current.append(characters[index])
                    if characters[index] == character {
                        // A doubled quote is the quote itself.
                        if index + 1 < characters.count, characters[index + 1] == character {
                            index += 1
                            current.append(characters[index])
                        } else {
                            break
                        }
                    }
                    index += 1
                }
                index += 1
                continue
            }
            if character == "$", engine == .postgres, let tag = dollarTag(characters, at: index) {
                current.append(contentsOf: tag)
                index += tag.count
                while index < characters.count {
                    if characters[index] == "$", Array(characters[index..<min(characters.count, index + tag.count)]) == Array(tag) {
                        current.append(contentsOf: tag)
                        index += tag.count
                        break
                    }
                    current.append(characters[index])
                    index += 1
                }
                continue
            }
            if character == ";" {
                flush()
            } else {
                current.append(character)
            }
            index += 1
        }
        flush()
        return result
    }

    /// `$$` or `$tag$` starting at `index`.
    private static func dollarTag(_ characters: [Character], at index: Int) -> String? {
        var end = index + 1
        while end < characters.count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" { end += 1 }
        guard end < characters.count, characters[end] == "$" else { return nil }
        // `$1` is a parameter, not a tag.
        if end > index + 1, characters[index + 1].isNumber { return nil }
        return String(characters[index...end])
    }

    /// The statement's first word, upper-cased, after comments and spaces.
    static func firstWord(_ statement: String) -> String? {
        let text = withoutComments(statement, keepingStrings: false)
        let word = text.drop { !$0.isLetter }.prefix { $0.isLetter || $0 == "_" }
        return word.isEmpty ? nil : word.uppercased()
    }

    /// The text without its comments; and without its strings' contents too, unless they are kept.
    static func withoutComments(_ sql: String, keepingStrings: Bool) -> String {
        var result = ""
        let characters = Array(sql)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "-" && next == "-" {
                while index < characters.count, characters[index] != "\n" { index += 1 }
                result.append(" ")
                continue
            }
            if character == "/" && next == "*" {
                index += 2
                while index < characters.count, !(characters[index] == "*" && index + 1 < characters.count && characters[index + 1] == "/") { index += 1 }
                index += 2
                result.append(" ")
                continue
            }
            if character == "'" {
                index += 1
                var content = ""
                while index < characters.count {
                    if characters[index] == "'" {
                        if index + 1 < characters.count, characters[index + 1] == "'" { content.append("'"); index += 2; continue }
                        break
                    }
                    content.append(characters[index])
                    index += 1
                }
                index += 1
                result.append(keepingStrings ? " \(content) " : " '' ")
                continue
            }
            result.append(character)
            index += 1
        }
        return result
    }
}
