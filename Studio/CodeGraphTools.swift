import AgentKit
import Foundation

/// The project's code as its language servers know it, for agents (the user, 2026-12-14: tokens): where a class or
/// function is, who uses it, what a file holds — answered in a few lines instead of grep and whole files read, which
/// then go with every later step of the turn.
struct CodeGraphTool: AgentKit.Tool {
    let spec: ToolSpec
    let answer: @Sendable (JSONValue) async throws -> String

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        do {
            return ToolResult(try await answer(arguments))
        } catch {
            return ToolResult(error.localizedDescription, isError: true)
        }
    }

    private static func schema(_ properties: [(String, String, String)], required: [String]) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(Dictionary(uniqueKeysWithValues: properties.map { name, type, description in
                (name, JSONValue.object(["type": .string(type), "description": .string(description)]))
            })),
            "required": .array(required.map(JSONValue.string)),
        ])
    }

    static let fileArgument = ("file", "string", "The file's path, relative to the project or absolute.")
    static let lineArgument = ("line", "integer", "The line, from 1.")
    static let symbolArgument = ("symbol", "string", "The name as written on that line, such as a class, method or variable.")

    static let findSymbol = ToolSpec(
        name: "find_symbol",
        description: "Find where classes, functions, methods and other declarations of the project are, by name (part of it works), through the language server: each as kind, name, file:line. Use it before grep or reading files to locate code.",
        inputSchema: schema([("query", "string", "The name, or part of it."),
                             ("file", "string", "Any file of the language to search, such as a .kt file, when no file of it was looked at yet.")],
                            required: ["query"]),
        risk: .read)

    static let definition = ToolSpec(
        name: "go_to_definition",
        description: "Where the symbol on a line is defined, through the language server: file:line and that line's text.",
        inputSchema: schema([fileArgument, lineArgument, symbolArgument], required: ["file", "line", "symbol"]),
        risk: .read)

    static let references = ToolSpec(
        name: "find_references",
        description: "Every place the symbol on a line is used, through the language server: file:line and each line's text. Use it to see who calls a method or uses a class before changing it.",
        inputSchema: schema([fileArgument, lineArgument, symbolArgument], required: ["file", "line", "symbol"]),
        risk: .read)

    static let outline = ToolSpec(
        name: "code_outline",
        description: "A file's outline — its types, functions, methods and properties with their lines — without reading the whole file. Read only the part you need afterwards.",
        inputSchema: schema([fileArgument], required: ["file"]),
        risk: .read)

    /// LSP's symbol kinds, in words.
    static func kind(_ value: Int) -> String {
        switch value {
        case 2: "module"
        case 3: "namespace"
        case 4: "package"
        case 5: "class"
        case 6: "method"
        case 7: "property"
        case 8: "field"
        case 9: "constructor"
        case 10: "enum"
        case 11: "interface"
        case 12: "function"
        case 13: "variable"
        case 14: "constant"
        case 22: "enum member"
        case 23: "struct"
        case 26: "type parameter"
        default: "symbol"
        }
    }

    /// The column where `symbol` stands on `text`, at a word's edge; nil when it isn't there.
    static func column(of symbol: String, in text: String) -> Int? {
        guard !symbol.isEmpty else { return nil }
        let characters = Array(text.utf16)
        let target = Array(symbol.utf16)
        guard characters.count >= target.count else { return nil }
        func isWord(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$"
        }
        var fallback: Int?
        for start in 0...(characters.count - target.count) where Array(characters[start..<start + target.count]) == target {
            let before = start == 0 || !isWord(characters[start - 1])
            let after = start + target.count == characters.count || !isWord(characters[start + target.count])
            if before && after { return start }
            if fallback == nil { fallback = start }
        }
        return fallback
    }
}

extension TaskWorkspace {
    /// `find_symbol`, `go_to_definition`, `find_references` and `code_outline` over the project's language servers —
    /// the editor's own, started for the file asked about.
    func codeGraphTools() -> [any AgentKit.Tool] {
        [
            CodeGraphTool(spec: CodeGraphTool.findSymbol) { [weak self] arguments in
                guard let self else { throw CodeGraphFailure.gone }
                return try await self.findSymbol(arguments["query"]?.stringValue ?? "", near: arguments["file"]?.stringValue)
            },
            CodeGraphTool(spec: CodeGraphTool.definition) { [weak self] arguments in
                guard let self else { throw CodeGraphFailure.gone }
                return try await self.lookUp(arguments, references: false)
            },
            CodeGraphTool(spec: CodeGraphTool.references) { [weak self] arguments in
                guard let self else { throw CodeGraphFailure.gone }
                return try await self.lookUp(arguments, references: true)
            },
            CodeGraphTool(spec: CodeGraphTool.outline) { [weak self] arguments in
                guard let self else { throw CodeGraphFailure.gone }
                return try await self.outline(arguments["file"]?.stringValue ?? "")
            },
        ]
    }

    /// The file's path on the project's host and its text.
    private func codeFile(_ given: String) async throws -> (url: URL, text: String) {
        let folders = languages.folders
        guard let root = folders.first else { throw CodeGraphFailure.noCode }
        let trimmed = given.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw CodeGraphFailure.say("Name the file.") }
        let path = ((trimmed.hasPrefix("/") ? trimmed : (root as NSString).appendingPathComponent(trimmed)) as NSString).standardizingPath
        // The project's files only: these tools read without asking, and quote a line back when the symbol isn't on
        // it — a file elsewhere (~/.aws/credentials) would be read past read_file's question about secrets.
        guard folders.contains(where: { path.hasPrefix(($0 as NSString).standardizingPath + "/") }) else {
            throw CodeGraphFailure.say("\(trimmed) is outside the project: these tools read only its files.")
        }
        guard let data = try? await languages.host.read(path) else { throw CodeGraphFailure.say("There's no file \(trimmed).") }
        return (URL(filePath: path), String(decoding: data, as: UTF8.self))
    }

    /// A path as the agent gave it: relative to the project's first folder where it is inside it.
    private func shown(_ path: String) -> String {
        for root in languages.folders where path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return path
    }

    private func findSymbol(_ query: String, near file: String?) async throws -> String {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { throw CodeGraphFailure.say("Give a name to look for.") }
        var near: URL?
        if let file, !file.isEmpty {
            let found = try await codeFile(file)
            _ = await patiently { await self.languages.symbols(found.url, text: found.text) }
            near = found.url
        } else if let sample = try await sourceFile() {
            // A server answers once a file of its language is open: one of the project's sources starts it.
            _ = await patiently { await self.languages.symbols(sample.url, text: sample.text) }
            near = sample.url
        }
        // Servers match loosely and list their build folders too: the project's own symbols whose names hold the
        // query come first, the rest only when there are none.
        let all = await patiently { await self.languages.workspaceSymbols(query, near: near) }
            .filter { !$0.location.path.contains("/.build/") && !$0.location.path.contains("/node_modules/") }
        let named = all.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let symbols = (named.isEmpty ? all : named).sorted { ($0.name.caseInsensitiveCompare(query) == .orderedSame ? 0 : 1, $0.name.count) < ($1.name.caseInsensitiveCompare(query) == .orderedSame ? 0 : 1, $1.name.count) }
        guard !symbols.isEmpty else {
            return "Nothing named like “\(query)” — or the language server is still reading the project; try again in a moment, or grep."
        }
        return symbols.prefix(60).map { symbol in
            let container = symbol.container.map { " in \($0)" } ?? ""
            return "\(CodeGraphTool.kind(symbol.kind)) \(symbol.name)\(container) — \(shown(symbol.location.path)):\(symbol.location.line + 1)"
        }.joined(separator: "\n") + (symbols.count > 60 ? "\n… \(symbols.count - 60) more; narrow the name." : "")
    }

    /// Asks again while the answer is empty and a server is still starting or has only just opened the file:
    /// a server opened by the question answers nothing until it has read the file, for up to 20 seconds.
    private func patiently<T>(_ ask: () async -> [T]) async -> [T] {
        var waited = Duration.zero
        var pause = Duration.milliseconds(300)
        while true {
            let found = await ask()
            guard found.isEmpty, waited < .seconds(20), !Task.isCancelled else { return found }
            try? await Task.sleep(for: pause)
            waited += pause
            pause = min(pause * 2, .seconds(3))
        }
    }

    /// One of the project's source files, for a language server to start on.
    private func sourceFile() async throws -> (url: URL, text: String)? {
        guard let root = languages.folders.first else { throw CodeGraphFailure.noCode }
        let pattern = "\\.(kt|java|swift|ts|tsx|js|go|py|dart|rs|cs|vue|php|rb|c|cpp|m)$"
        let listed = try? await languages.host.run("git ls-files | grep -E '\(pattern)' | grep -v -i test | head -1", in: root, timeout: .seconds(20)).output
        guard let first = listed?.split(separator: "\n").first.map(String.init), !first.isEmpty else { return nil }
        return try? await codeFile(first)
    }

    private func lookUp(_ arguments: JSONValue, references: Bool) async throws -> String {
        let file = try await codeFile(arguments["file"]?.stringValue ?? "")
        let symbol = arguments["symbol"]?.stringValue ?? ""
        guard let line = arguments["line"]?.intValue, line >= 1 else { throw CodeGraphFailure.say("Give the line, from 1.") }
        let lines = file.text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.indices.contains(line - 1) else { throw CodeGraphFailure.say("The file has \(lines.count) lines.") }
        guard let column = CodeGraphTool.column(of: symbol, in: String(lines[line - 1])) else {
            throw CodeGraphFailure.say("“\(symbol)” isn't on line \(line): \(lines[line - 1].trimmingCharacters(in: .whitespaces))")
        }
        let position = (line: line - 1, character: column)
        if references {
            var seen = Set<String>()
            let usages = try await languages.usages(file.url, text: file.text, at: position)
                .filter { seen.insert("\($0.location.path):\($0.location.line)").inserted }
            guard !usages.isEmpty else { return "No uses of \(symbol) found." }
            return usages.prefix(100).map { "\(shown($0.location.path)):\($0.location.line + 1): \($0.text.trimmingCharacters(in: .whitespaces))" }
                .joined(separator: "\n") + (usages.count > 100 ? "\n… \(usages.count - 100) more." : "")
        }
        let places = await patiently { await self.languages.definitions(file.url, text: file.text, at: position) }
        guard !places.isEmpty else { return "No definition of \(symbol) found: it may come from a library the server doesn't see." }
        var answer: [String] = []
        for place in places.prefix(10) {
            let text = (try? await languages.host.read(place.path)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let all = text.split(separator: "\n", omittingEmptySubsequences: false)
            let shownLine = all.indices.contains(place.line) ? all[place.line].trimmingCharacters(in: .whitespaces) : ""
            answer.append("\(shown(place.path)):\(place.line + 1): \(shownLine)")
        }
        return answer.joined(separator: "\n")
    }

    private func outline(_ given: String) async throws -> String {
        let file = try await codeFile(given)
        let symbols = await patiently { await self.languages.symbols(file.url, text: file.text) }
        guard !symbols.isEmpty else { return "No outline: no language server reads this kind of file, or it is still starting." }
        let lines = file.text.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(shown(file.url.path(percentEncoded: false))) — \(lines) lines\n" + symbols.prefix(300).map { symbol in
            let container = symbol.container.map { "  (\($0))" } ?? ""
            return "\(symbol.location.line + 1): \(CodeGraphTool.kind(symbol.kind)) \(symbol.name)\(container)"
        }.joined(separator: "\n")
    }
}

enum CodeGraphFailure: LocalizedError {
    case gone, noCode
    case say(String)

    var errorDescription: String? {
        switch self {
        case .gone: "The project is closed."
        case .noCode: "The project's code isn't open in AI Studio yet: open its Code page once, then ask again."
        case .say(let text): text
        }
    }
}
