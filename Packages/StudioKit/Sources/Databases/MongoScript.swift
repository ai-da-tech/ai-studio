import Foundation

/// A mongosh script run as a query is: written, run with ⌘↩, its result shown — documents as documents, anything
/// else as text — instead of a shell to type into. mongosh runs it once and ends; the connection string goes in its
/// environment, never on its command line.
public enum MongoScript {
    /// Documents read from a cursor at most, so `db.orders.find()` doesn't bring a whole collection in.
    public static let documentLimit = 100

    /// What a run gave.
    public enum Outcome: Sendable, Equatable {
        /// An array of documents, or a cursor's first `documentLimit`.
        case documents([BSONDocument])
        /// Any other value, as mongosh's Extended JSON.
        case value(String)
        /// Nothing to show: the script ended on a statement, as `const x = 1` or a loop.
        case done
        case failed(String)
    }

    /// Whether the script may change the database: it calls a method that writes, drops or runs a command, or an
    /// aggregation that writes with `$out` or `$merge`. Asked about before it runs, as a SQL statement that isn't a
    /// SELECT is.
    public static func mayWrite(_ script: String) -> Bool {
        let writes = ["insert", "update", "delete", "remove", "replace", "drop", "create", "rename", "bulkWrite",
                      "findOneAndUpdate", "findOneAndReplace", "findOneAndDelete", "findAndModify", "save", "runCommand",
                      "adminCommand", "shardCollection", "grant", "revoke", "eval"]
        let pattern = "\\.\\s*(" + writes.joined(separator: "|") + ")[A-Za-z]*\\s*\\(|\\$out\\b|\\$merge\\b"
        return script.range(of: pattern, options: .regularExpression) != nil
    }

    /// mongosh running `script` in `database` and printing what its last expression gives as canonical Extended JSON.
    public static func launch(_ mongosh: String, uri: String, database: String?, script: String) -> MongoCommandLine.Launch {
        var wrapped = "db = connect(process.env.\(MongoCommandLine.uriVariable))"
        if let database { wrapped += ".getSiblingDB(\(MongoCommandLine.jsonString(database)))" }
        wrapped += ";\n"
        let (body, last) = splitLast(script)
        wrapped += body + "\n"
        if let last {
            // At the script's top level, where mongosh waits for its calls, so a cursor is read here.
            wrapped += """
            let __studioResult = (\(last)
            );
            if (__studioResult && typeof __studioResult.hasNext === "function" && typeof __studioResult.next === "function") {
              const __studioDocuments = [];
              while (__studioDocuments.length < \(documentLimit) && __studioResult.hasNext()) __studioDocuments.push(__studioResult.next());
              __studioResult = __studioDocuments;
            }
            __studioResult
            """
        } else {
            wrapped += "undefined"
        }
        return MongoCommandLine.Launch(executable: mongosh, arguments: ["--nodb", "--quiet", "--json=canonical", "--eval", wrapped],
                                       environment: [MongoCommandLine.uriVariable: uri])
    }

    /// What mongosh printed, read: with `--json` an error comes as a JSON object with its message too.
    public static func outcome(output: String, errors: String, status: Int32) -> Outcome {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let node = JSONNode.parse(text)
        guard status == 0 else {
            if let message = node?["message"], case .string(let line) = message { return .failed(line) }
            let said = [text, errors.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty }.joined(separator: "\n")
            return .failed(said.isEmpty ? "mongosh ended with status \(status)." : said)
        }
        guard let node else { return text.isEmpty ? .done : .value(text) }
        if case .array(let items) = node, !items.isEmpty, items.allSatisfy({ if case .object = $0 { true } else { false } }) {
            return .documents(items.map { BSONDocument(ejson: $0.json, shell: $0.pretty()) })
        }
        return .value(node.pretty())
    }

    /// The script before its last statement, and that statement when it is an expression whose value is shown —
    /// nil for a declaration, a loop and the like. Statements end at a `;` or a line break outside brackets, strings
    /// and comments; a line that goes on with `.limit(2)`, or one left hanging on an operator, is the same statement.
    static func splitLast(_ script: String) -> (body: String, last: String?) {
        // A closing `;` or blank line isn't a statement of its own.
        var script = script
        while let end = script.last, end.isWhitespace || end == ";" { script.removeLast() }
        let characters = Array(script)
        var depth = 0
        var lastBoundary = 0
        var index = 0
        func nextSignificant(from start: Int) -> Character? {
            var i = start
            while i < characters.count {
                let c = characters[i]
                if c == "/" && i + 1 < characters.count && characters[i + 1] == "/" {
                    while i < characters.count && characters[i] != "\n" { i += 1 }
                    continue
                }
                if !c.isWhitespace { return c }
                i += 1
            }
            return nil
        }
        func previousSignificant(before end: Int) -> Character? {
            var i = end - 1
            while i >= 0 { if !characters[i].isWhitespace { return characters[i] }; i -= 1 }
            return nil
        }
        while index < characters.count {
            let c = characters[index]
            switch c {
            case "\"", "'", "`":
                index += 1
                while index < characters.count && characters[index] != c {
                    if characters[index] == "\\" { index += 1 }
                    index += 1
                }
            case "/" where index + 1 < characters.count && characters[index + 1] == "/":
                while index < characters.count && characters[index] != "\n" { index += 1 }
                continue
            case "/" where index + 1 < characters.count && characters[index + 1] == "*":
                index += 2
                while index + 1 < characters.count && !(characters[index] == "*" && characters[index + 1] == "/") { index += 1 }
                index += 1
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth = max(0, depth - 1)
            case ";" where depth == 0:
                lastBoundary = index + 1
            case "\n" where depth == 0:
                let hanging = previousSignificant(before: index).map { ".,([{+-*/=&|?:!<>".contains($0) } ?? false
                let continues = nextSignificant(from: index + 1).map { ".?)]}".contains($0) } ?? false
                if !hanging && !continues { lastBoundary = index + 1 }
            default: break
            }
            index += 1
        }
        let body = String(characters[..<min(lastBoundary, characters.count)])
        var last = String(characters[min(lastBoundary, characters.count)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        while last.hasSuffix(";") { last.removeLast() }
        last = last.trimmingCharacters(in: .whitespacesAndNewlines)
        if last.isEmpty || startsWithStatementWord(last) || isOnlyComment(last) {
            return (script, nil)
        }
        return (body, last)
    }

    private static func startsWithStatementWord(_ text: String) -> Bool {
        let words = ["const", "let", "var", "if", "for", "while", "do", "function", "class", "return", "try", "switch",
                     "throw", "import", "export", "use", "show"]
        let first = text.prefix { $0.isLetter || $0 == "_" || $0 == "$" }
        return words.contains(String(first))
    }

    private static func isOnlyComment(_ text: String) -> Bool {
        text.split(separator: "\n").allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// Runs the script and reads what it gave. Cancelling the task ends mongosh.
    public static func run(_ mongosh: String, uri: String, database: String?, script: String) async -> Outcome {
        let launch = launch(mongosh, uri: uri, database: database, script: script)
        let process = Process()
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let ended: @Sendable () async -> Int32
        do {
            ended = try ProcessExit.launch(process)
        } catch {
            return .failed(error.localizedDescription)
        }
        return await withTaskCancellationHandler {
            async let out = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
            async let err = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }.value
            let (stdout, stderr) = await (out, err)
            let status = await ended()
            if Task.isCancelled { return .failed("Stopped.") }
            return outcome(output: String(decoding: stdout, as: UTF8.self), errors: String(decoding: stderr, as: UTF8.self),
                           status: status)
        } onCancel: {
            process.terminate()
        }
    }
}
