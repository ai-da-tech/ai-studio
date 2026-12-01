import AgentKit
import Environments
import Foundation

/// A language's server, as AI Studio starts it on the project's host: the first of its usual programs there,
/// and how to install one when there is none.
public struct LanguageServerSpec: Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    /// File extensions, lowercased, and the LSP language id each one is.
    public let languages: [String: String]
    /// Files that mark a project's root for this language, nearest first.
    public let roots: [String]
    /// Candidate commands, the first found on the host's PATH is started.
    public let commands: [String]
    /// A command that installs a server where none is found.
    public let install: String?

    public static let all: [LanguageServerSpec] = [
        LanguageServerSpec(id: "go", title: "Go (gopls)", languages: ["go": "go"], roots: ["go.work", "go.mod"],
                           commands: ["gopls"], install: "go install golang.org/x/tools/gopls@latest"),
        LanguageServerSpec(id: "python", title: "Python (Pyright)", languages: ["py": "python", "pyi": "python"], roots: ["pyproject.toml", "setup.py", "requirements.txt"],
                           commands: ["basedpyright-langserver --stdio", "pyright-langserver --stdio", "pylsp"], install: "npm install -g pyright"),
        LanguageServerSpec(id: "typescript", title: "TypeScript and JavaScript",
                           languages: ["ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescriptreact",
                                       "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascriptreact"],
                           roots: ["tsconfig.json", "jsconfig.json", "package.json"],
                           commands: ["typescript-language-server --stdio"], install: "npm install -g typescript@6 typescript-language-server"),
        LanguageServerSpec(id: "rust", title: "Rust (rust-analyzer)", languages: ["rs": "rust"], roots: ["Cargo.toml"],
                           commands: ["rust-analyzer"], install: "rustup component add rust-analyzer"),
        LanguageServerSpec(id: "swift", title: "Swift (SourceKit-LSP)", languages: ["swift": "swift"], roots: ["Package.swift"],
                           commands: ["xcrun sourcekit-lsp", "sourcekit-lsp"], install: nil),
        LanguageServerSpec(id: "c", title: "C, C++ and Objective-C (clangd)",
                           languages: ["c": "c", "h": "c", "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "m": "objective-c", "mm": "objective-cpp"],
                           roots: ["compile_commands.json", "CMakeLists.txt", "Makefile"],
                           commands: ["clangd", "xcrun clangd"], install: nil),
        LanguageServerSpec(id: "dart", title: "Dart and Flutter", languages: ["dart": "dart"], roots: ["pubspec.yaml"],
                           commands: ["dart language-server --protocol=lsp --client-id=ai-studio"], install: nil),
        LanguageServerSpec(id: "csharp", title: "C# (csharp-ls)", languages: ["cs": "csharp"], roots: ["*.sln", "*.csproj"],
                           commands: ["csharp-ls"], install: "dotnet tool install --global csharp-ls --version 0.28.0"),
    ]

    /// The server and the LSP language id for a file, by its extension.
    public static func forFile(_ name: String) -> (spec: LanguageServerSpec, languageID: String)? {
        let ext = (name as NSString).pathExtension.lowercased()
        for spec in all { if let id = spec.languages[ext] { return (spec, id) } }
        return nil
    }

    /// Runs the first of `commands` the host has, or says none is there (exit 127).
    var launchScript: String {
        let tries = commands.map { command -> String in
            let program = command.split(separator: " ").first.map(String.init) ?? command
            let check = program == "xcrun" ? "xcrun --find \(command.split(separator: " ")[1]) >/dev/null 2>&1" : "command -v \(program) >/dev/null 2>&1"
            return "if \(check); then exec \(command); fi"
        }
        return (tries + ["echo 'No \(title) language server on this host.' >&2; exit 127"]).joined(separator: "; ")
    }
}

/// A completion the server offers.
public struct LSPCompletion: Sendable, Equatable {
    public let label: String
    public let detail: String?
    public let documentation: String?
    /// What goes in: the edit's text, else `insertText`, else the label.
    public let insert: String
    /// The text it replaces, as LSP positions (0-based line, UTF-16 column), when the server says.
    public let replaces: LSPRange?
    /// LSP's CompletionItemKind: 2 method, 3 function, 6 variable, 7 class, 9 module, 14 keyword…
    public let kind: Int
}

public struct LSPPosition: Sendable, Equatable, Hashable {
    /// 0-based.
    public let line: Int
    /// 0-based, in UTF-16 code units.
    public let character: Int
    public init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }
}

public struct LSPRange: Sendable, Equatable, Hashable {
    public let start: LSPPosition
    public let end: LSPPosition
}

public struct LSPLocation: Sendable, Equatable {
    public let path: String
    public let range: LSPRange
}

public struct LSPDiagnostic: Sendable, Equatable, Hashable {
    public enum Severity: Int, Sendable { case error = 1, warning, information, hint }
    public let range: LSPRange
    public let severity: Severity
    public let message: String
    /// Who said it: `compiler`, `staticcheck`, `ruff`…
    public let source: String?
}

/// One language server for one root folder on the project's host: documents opened and changed as the editor
/// has them, and what it knows about them asked for.
public actor LanguageServer {
    public let spec: LanguageServerSpec
    public let root: String
    private let connection: LSPConnection
    private var versions: [String: Int] = [:]
    private var capabilities: JSONValue = .null
    /// Diagnostics as the server publishes them: a file's path and its whole list.
    public nonisolated let diagnostics: AsyncStream<(path: String, items: [LSPDiagnostic])>
    private let diagnosticSink: AsyncStream<(path: String, items: [LSPDiagnostic])>.Continuation
    /// The server's standard error, the latest of it.
    public private(set) var log = ""

    func remember(_ text: String) {
        log = String((log + text).suffix(4000))
    }

    /// Characters after which completion starts by itself, as the server says.
    public private(set) var triggerCharacters: Set<String> = ["."]

    public static func start(_ spec: LanguageServerSpec, root: String, on host: any ProjectHost) async throws -> LanguageServer {
        let channel = try ProcessChannel(host.launch("sh -c " + quote(spec.launchScript), in: root))
        let server = LanguageServer(spec: spec, root: root, connection: LSPConnection(channel: channel))
        // What the server says on standard error, kept for when it doesn't start.
        Task { [weak server] in
            for await text in channel.diagnostics { await server?.remember(text) }
        }
        do {
            try await server.initialize()
        } catch {
            try? await Task.sleep(for: .milliseconds(200))
            let said = await server.log.trimmingCharacters(in: .whitespacesAndNewlines)
            await server.stop()
            throw said.isEmpty ? error : LSPError(said)
        }
        return server
    }

    private init(spec: LanguageServerSpec, root: String, connection: LSPConnection) {
        self.spec = spec
        self.root = root
        self.connection = connection
        (diagnostics, diagnosticSink) = AsyncStream.makeStream(of: (path: String, items: [LSPDiagnostic]).self)
    }

    private func initialize() async throws {
        let rootURI = Self.uri(root)
        capabilities = try await connection.request("initialize", .object([
            "processId": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": .object(["name": .string("AI Studio")]),
            "rootUri": .string(rootURI), "rootPath": .string(root),
            "workspaceFolders": .array([.object(["uri": .string(rootURI), "name": .string((root as NSString).lastPathComponent)])]),
            "capabilities": .object([
                "textDocument": .object([
                    "synchronization": .object(["didSave": .bool(true)]),
                    "completion": .object(["completionItem": .object([
                        "snippetSupport": .bool(false), "documentationFormat": .array([.string("plaintext"), .string("markdown")]),
                    ])]),
                    "hover": .object(["contentFormat": .array([.string("plaintext"), .string("markdown")])]),
                    "definition": .object(["linkSupport": .bool(false)]),
                    "publishDiagnostics": .object(["relatedInformation": .bool(false)]),
                ]),
                "workspace": .object(["workspaceFolders": .bool(true), "configuration": .bool(true)]),
                "window": .object(["workDoneProgress": .bool(false)]),
            ]),
        ]), timeout: .seconds(120))["capabilities"] ?? .null
        let triggers = capabilities["completionProvider"]?["triggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if !triggers.isEmpty { triggerCharacters = Set(triggers) }
        await connection.notify("initialized", .object([:]))
        let sink = diagnosticSink
        Task { [connection] in
            for await note in connection.notifications where note.method == "textDocument/publishDiagnostics" {
                guard let uri = note.params["uri"]?.stringValue else { continue }
                let items = (note.params["diagnostics"]?.arrayValue ?? []).compactMap(Self.diagnostic)
                sink.yield((path: Self.path(uri), items: items))
            }
            sink.finish()
        }
    }

    // MARK: Documents

    public func open(_ path: String, languageID: String, text: String) async {
        versions[path] = 1
        await connection.notify("textDocument/didOpen", .object(["textDocument": .object([
            "uri": .string(Self.uri(path)), "languageId": .string(languageID), "version": .number(1), "text": .string(text),
        ])]))
    }

    /// The whole new text: servers take full syncs, and files are small enough.
    public func change(_ path: String, text: String) async {
        let version = (versions[path] ?? 1) + 1
        versions[path] = version
        await connection.notify("textDocument/didChange", .object([
            "textDocument": .object(["uri": .string(Self.uri(path)), "version": .number(Double(version))]),
            "contentChanges": .array([.object(["text": .string(text)])]),
        ]))
    }

    public func save(_ path: String) async {
        await connection.notify("textDocument/didSave", .object(["textDocument": .object(["uri": .string(Self.uri(path))])]))
    }

    public func close(_ path: String) async {
        versions[path] = nil
        await connection.notify("textDocument/didClose", .object(["textDocument": .object(["uri": .string(Self.uri(path))])]))
    }

    public var openPaths: Set<String> { Set(versions.keys) }

    // MARK: Questions

    public func completion(_ path: String, at position: LSPPosition) async throws -> [LSPCompletion] {
        let result = try await connection.request("textDocument/completion", Self.at(path, position))
        let items = result.arrayValue ?? result["items"]?.arrayValue ?? []
        return items.compactMap { item in
            // clangd marks completions that add an #include with a bullet, and pads the others to line up.
            guard let raw = item["label"]?.stringValue else { return nil }
            let label = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "•")))
            let edit = item["textEdit"]
            let text = edit?["newText"]?.stringValue ?? item["insertText"]?.stringValue ?? label
            let range = (edit?["range"] ?? edit?["replace"]).flatMap(Self.range)
            return LSPCompletion(label: label, detail: item["detail"]?.stringValue, documentation: Self.text(item["documentation"]),
                                 insert: text, replaces: range, kind: item["kind"]?.intValue ?? 1)
        }
    }

    /// The hover's text, plain or Markdown.
    public func hover(_ path: String, at position: LSPPosition) async throws -> String? {
        let result = try await connection.request("textDocument/hover", Self.at(path, position))
        let text = Self.text(result["contents"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    public func definition(_ path: String, at position: LSPPosition) async throws -> [LSPLocation] {
        let result = try await connection.request("textDocument/definition", Self.at(path, position))
        let list = result.arrayValue ?? (result == .null ? [] : [result])
        return list.compactMap { item in
            guard let uri = (item["uri"] ?? item["targetUri"])?.stringValue,
                  let range = Self.range(item["range"] ?? item["targetSelectionRange"] ?? .null) else { return nil }
            return LSPLocation(path: Self.path(uri), range: range)
        }
    }

    public func stop() async {
        _ = try? await connection.request("shutdown", .null, timeout: .seconds(5))
        await connection.notify("exit", .null)
        await connection.close()
        diagnosticSink.finish()
    }

    // MARK: LSP's shapes

    static func uri(_ path: String) -> String { URL(filePath: path).absoluteString }

    static func path(_ uri: String) -> String {
        URL(string: uri).map { $0.path(percentEncoded: false) } ?? uri
    }

    static func at(_ path: String, _ position: LSPPosition) -> JSONValue {
        .object([
            "textDocument": .object(["uri": .string(uri(path))]),
            "position": .object(["line": .number(Double(position.line)), "character": .number(Double(position.character))]),
        ])
    }

    static func position(_ value: JSONValue) -> LSPPosition? {
        guard let line = value["line"]?.intValue, let character = value["character"]?.intValue else { return nil }
        return LSPPosition(line: line, character: character)
    }

    static func range(_ value: JSONValue) -> LSPRange? {
        guard let start = value["start"].flatMap(position), let end = value["end"].flatMap(position) else { return nil }
        return LSPRange(start: start, end: end)
    }

    static func diagnostic(_ value: JSONValue) -> LSPDiagnostic? {
        guard let range = value["range"].flatMap(range), let message = value["message"]?.stringValue else { return nil }
        return LSPDiagnostic(range: range, severity: LSPDiagnostic.Severity(rawValue: value["severity"]?.intValue ?? 1) ?? .error,
                             message: message, source: value["source"]?.stringValue)
    }

    /// MarkupContent, a MarkedString, a list of them, or plain text.
    static func text(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.stringValue { return text }
        if let text = value["value"]?.stringValue { return text }
        if let list = value.arrayValue { return list.compactMap { text($0) }.joined(separator: "\n\n") }
        return nil
    }

    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
