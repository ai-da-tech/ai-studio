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
    /// Only its problems are taken, beside the language's main server: a linter such as Ruff.
    public var isLinter = false
    /// The settings it asks for through `workspace/configuration`, as its editor extension would send them;
    /// `${root}` and `${rootURI}` are the project root's.
    public var settings: JSONValue? = nil
    /// A script that starts the server, in place of trying `commands`: one that fetches it first, as JDT LS.
    public var launch: String? = nil
    /// `initializationOptions` of `initialize`; `${npmRoot}` is where the host's npm keeps global packages.
    public var initializationOptions: JSONValue? = nil
    /// Starts only inside a project with one of `roots`, as Angular's beside TypeScript; without, the file has
    /// no such server.
    public var needsRoot = false

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public static let all: [LanguageServerSpec] = [
        LanguageServerSpec(id: "go", title: "Go (gopls)", languages: ["go": "go"], roots: ["go.work", "go.mod"],
                           commands: ["gopls"], install: "go install golang.org/x/tools/gopls@latest"),
        LanguageServerSpec(id: "python", title: "Python (Pyright)", languages: ["py": "python", "pyi": "python"], roots: ["pyproject.toml", "setup.py", "requirements.txt"],
                           commands: ["basedpyright-langserver --stdio", "pyright-langserver --stdio", "pylsp"], install: "npm install -g pyright"),
        LanguageServerSpec(id: "ruff", title: "Ruff", languages: ["py": "python", "pyi": "python"], roots: ["pyproject.toml", "ruff.toml", ".ruff.toml"],
                           commands: ["ruff server"], install: "pip install --user ruff", isLinter: true),
        LanguageServerSpec(id: "eslint", title: "ESLint",
                           languages: ["ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescriptreact",
                                       "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascriptreact"],
                           roots: ["eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts", ".eslintrc.json", ".eslintrc.js", ".eslintrc.cjs", "package.json"],
                           commands: ["vscode-eslint-language-server --stdio"], install: "npm install -g vscode-langservers-extracted", isLinter: true,
                           settings: .object([
                               "validate": .string("on"), "packageManager": .string("npm"), "useESLintClass": .bool(false),
                               "experimental": .object(["useFlatConfig": .bool(false)]),
                               "codeActionOnSave": .object(["enable": .bool(false), "mode": .string("all")]),
                               "format": .bool(false), "quiet": .bool(false), "onIgnoredFiles": .string("off"), "options": .object([:]),
                               "rulesCustomizations": .array([]), "run": .string("onType"), "problems": .object(["shortenToSingleLine": .bool(false)]),
                               "nodePath": .null, "workingDirectory": .object(["mode": .string("location")]),
                               "workspaceFolder": .object(["uri": .string("${rootURI}"), "name": .string("${root}")]),
                               "codeAction": .object([
                                   "disableRuleComment": .object(["enable": .bool(true), "location": .string("separateLine"), "commentStyle": .string("line")]),
                                   "showDocumentation": .object(["enable": .bool(true)]),
                               ]),
                           ])),
        // Vue's server keeps a single-file component's template and styles; its script is TypeScript's, through
        // the Vue plugin of tsserver, and what the Vue server asks tsserver goes through AI Studio.
        LanguageServerSpec(id: "vue", title: "Vue", languages: ["vue": "vue"], roots: ["package.json"],
                           commands: ["vue-language-server --stdio"],
                           install: "npm install -g @vue/language-server @vue/typescript-plugin typescript@6 typescript-language-server"),
        LanguageServerSpec(id: "typescript", title: "TypeScript and JavaScript",
                           languages: ["ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescriptreact",
                                       "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascriptreact", "vue": "vue"],
                           roots: ["tsconfig.json", "jsconfig.json", "package.json"],
                           commands: ["typescript-language-server --stdio"], install: "npm install -g typescript@6 typescript-language-server",
                           initializationOptions: .object([
                               "hostInfo": .string("AI Studio"),
                               "plugins": .array([.object([
                                   "name": .string("@vue/typescript-plugin"), "location": .string("${npmRoot}"), "languages": .array([.string("vue")]),
                               ])]),
                           ])),
        // Angular's beside TypeScript in a workspace with angular.json or nx.json: templates, inline and in
        // .html files, with the project's own TypeScript and Angular language service first.
        LanguageServerSpec(id: "angular", title: "Angular", languages: ["ts": "typescript", "tsx": "typescriptreact", "html": "html"], roots: ["angular.json", "nx.json"],
                           commands: [], install: "npm install -g @angular/language-server typescript@6",
                           launch: """
                           if command -v ngserver >/dev/null 2>&1; then g=$(npm root -g 2>/dev/null); \
                           exec ngserver --stdio --tsProbeLocations "$PWD/node_modules,$g" \
                           --ngProbeLocations "$PWD/node_modules/@angular/language-server/node_modules,$g/@angular/language-server/node_modules,$PWD/node_modules,$g"; fi; \
                           echo 'No Angular language server on this host.' >&2; exit 127
                           """,
                           needsRoot: true),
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
        LanguageServerSpec(id: "java", title: "Java (Eclipse JDT LS)", languages: ["java": "java"],
                           roots: ["pom.xml", "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", ".project"],
                           commands: [], install: nil, launch: JDTLS.script, initializationOptions: JDTLS.initializationOptions),
        LanguageServerSpec(id: "kotlin", title: "Kotlin (JetBrains Kotlin LSP)", languages: ["kt": "kotlin", "kts": "kotlin"],
                           roots: ["settings.gradle.kts", "settings.gradle", "build.gradle.kts", "build.gradle", "pom.xml"],
                           commands: [], install: nil, launch: KotlinLSP.script),
    ]

    /// The main server and the LSP language id for a file, by its extension.
    public static func forFile(_ name: String) -> (spec: LanguageServerSpec, languageID: String)? {
        let ext = (name as NSString).pathExtension.lowercased()
        for spec in all where !spec.isLinter { if let id = spec.languages[ext] { return (spec, id) } }
        return nil
    }

    /// Linters that also look at the file, beside its main server.
    public static func linters(for name: String) -> [LanguageServerSpec] {
        let ext = (name as NSString).pathExtension.lowercased()
        return all.filter { $0.isLinter && $0.languages[ext] != nil }
    }

    /// Servers beside the main one whose completions, hovers and definitions join its own: TypeScript in a Vue
    /// file, Angular in a TypeScript one.
    public static func companions(for name: String) -> [LanguageServerSpec] {
        let ext = (name as NSString).pathExtension.lowercased()
        let main = forFile(name)?.spec
        return all.filter { !$0.isLinter && $0 != main && $0.languages[ext] != nil }
    }

    /// Nx alone also marks React workspaces. Require Angular CLI configuration for TSX.
    public func rootMarkers(for path: String) -> [String] {
        if id == "angular", (path as NSString).pathExtension.lowercased() == "tsx" { return ["angular.json"] }
        return roots
    }

    /// Runs the first of `commands` the host has, or says none is there (exit 127).
    var launchScript: String {
        if let launch { return launch }
        let tries = commands.map { command -> String in
            let program = command.split(separator: " ").first.map(String.init) ?? command
            let check = program == "xcrun" ? "xcrun --find \(command.split(separator: " ")[1]) >/dev/null 2>&1" : "command -v \(program) >/dev/null 2>&1"
            return "if \(check); then exec \(command); fi"
        }
        // Homebrew's dotnet launcher can find its SDK while the csharp-ls apphost cannot.
        let setup = id == "csharp" ? """
        if [ -z "$DOTNET_ROOT" ]; then
          sdk=$(dotnet --list-sdks 2>/dev/null | sed -n 's|^.*\\[\\(/.*\\)/sdk\\]$|\\1|p' | tail -n 1)
          if [ -x "$sdk/dotnet" ]; then export DOTNET_ROOT="$sdk"; fi
        fi
        """ + "\n" : ""
        return setup + (tries + ["echo 'No \(title) language server on this host.' >&2; exit 127"]).joined(separator: "; ")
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
    /// Edits elsewhere that come with it: the import of what it names.
    public var extraEdits: [LSPTextEdit] = []
    /// What typing is matched against, where it isn't the label.
    public var filterText: String?
    /// `insert` is a snippet: `$1`, `${1:name}` mark places to fill in.
    public var isSnippet = false
    public var preselect = false
    public var deprecated = false
    /// The signature or module beside the label (`labelDetails`).
    public var labelDetail: String?
    /// Characters that accept it as they are typed: its own, else the server's for every item.
    public var commitCharacters: [String] = []
    /// The item as the server sent it, for `completionItem/resolve`.
    public var raw: JSONValue = .null

    public init(label: String, detail: String?, documentation: String?, insert: String, replaces: LSPRange?, kind: Int) {
        self.label = label
        self.detail = detail
        self.documentation = documentation
        self.insert = insert
        self.replaces = replaces
        self.kind = kind
    }
}

/// The parameters of the call being typed: its signatures, the one that fits, and the parameter the cursor is at.
public struct LSPSignatureHelp: Sendable, Equatable {
    public struct Signature: Sendable, Equatable {
        public let label: String
        public let documentation: String?
        /// Each parameter's place in the label, as UTF-16 offsets.
        public let parameters: [Range<Int>]
    }
    public let signatures: [Signature]
    public let active: Int
    public let activeParameter: Int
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
    public init(start: LSPPosition, end: LSPPosition) {
        self.start = start
        self.end = end
    }
}

/// A change to a file's text: `range` (LSP positions) becomes `text`.
public struct LSPTextEdit: Sendable, Equatable {
    public let range: LSPRange
    public let text: String

    public init(range: LSPRange, text: String) {
        self.range = range
        self.text = text
    }

    /// The text with the edits made, latest position first so earlier ones keep their places.
    public static func apply(_ edits: [LSPTextEdit], to text: String) -> String {
        let source = text as NSString
        let result = NSMutableString(string: text)
        func offset(_ position: LSPPosition) -> Int {
            var line = 0
            var index = 0
            while line < position.line && index < source.length {
                if source.character(at: index) == 10 { line += 1 }
                index += 1
            }
            var end = index
            while end < source.length && source.character(at: end) != 10 { end += 1 }
            return min(index + position.character, end)
        }
        let ordered = edits.sorted { ($0.range.start.line, $0.range.start.character) > ($1.range.start.line, $1.range.start.character) }
        for edit in ordered {
            let start = offset(edit.range.start)
            let end = max(offset(edit.range.end), start)
            result.replaceCharacters(in: NSRange(location: start, length: end - start), with: edit.text)
        }
        return result as String
    }
}

/// A fix or refactoring the server offers for a range: its edits, a command the server runs, or both.
public struct LSPCodeAction: Sendable, Equatable {
    public let title: String
    /// `quickfix`, `refactor.extract`, `source.organizeImports`…
    public let kind: String?
    public let isPreferred: Bool
    public let edits: [String: [LSPTextEdit]]
    /// A command to run on the server after the edits; it may send its own edits back.
    public let command: JSONValue?
}

public struct LSPLocation: Sendable, Equatable {
    public let path: String
    public let range: LSPRange
}

/// A type, function, property… a server names, with where it is.
public struct LSPSymbol: Sendable, Equatable {
    public let name: String
    /// LSP's SymbolKind: 5 class, 6 method, 12 function, 13 variable, 23 struct…
    public let kind: Int
    public let container: String?
    public let location: LSPLocation

    public init(name: String, kind: Int, container: String?, location: LSPLocation) {
        self.name = name
        self.kind = kind
        self.container = container
        self.location = location
    }
}

public struct LSPDiagnostic: Sendable, Equatable {
    public enum Severity: Int, Sendable { case error = 1, warning, information, hint }
    public let range: LSPRange
    public let severity: Severity
    public let message: String
    /// Who said it: `compiler`, `staticcheck`, `ruff`…
    public let source: String?
    /// The rule or error code as the server gave it, passed back when asking for fixes.
    public var code: JSONValue? = nil
}

/// One language server for one root folder on the project's host: documents opened and changed as the editor
/// has them, and what it knows about them asked for.
public actor LanguageServer {
    public nonisolated let spec: LanguageServerSpec
    public let root: String
    private let connection: LSPConnection
    private var documents: [String: DiagnosticDocument] = [:]
    private var nextVersion = 0
    private var pendingPush: [String: Task<Void, Never>] = [:]
    private var pulls: [String: Task<Void, Never>] = [:]
    private var capabilities: JSONValue = .null
    /// Diagnostics as the server publishes them: a file's path and its whole list.
    public nonisolated let diagnostics: AsyncStream<DiagnosticReport>
    private let diagnosticSink: AsyncStream<DiagnosticReport>.Continuation
    /// The server's standard error, the latest of it.
    public private(set) var log = ""

    func remember(_ text: String) {
        log = String((log + text).suffix(4000))
    }

    /// Characters after which completion starts by itself, as the server says.
    public private(set) var triggerCharacters: Set<String> = ["."]
    /// Characters after which the parameters of the call are shown: `(` and `,` mostly.
    public private(set) var signatureTriggers: Set<String> = []
    public var resolvesCompletions: Bool { capabilities["completionProvider"]?["resolveProvider"] == .bool(true) }

    public static func start(_ spec: LanguageServerSpec, root: String, on host: any ProjectHost) async throws -> LanguageServer {
        var spec = spec
        if let options = spec.initializationOptions, (try? JSONEncoder().encode(options)).map({ String(decoding: $0, as: UTF8.self).contains("${npmRoot}") }) == true {
            let found = try? await host.run("npm root -g", in: root, timeout: .seconds(20))
            let npmRoot = found.flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil } ?? ""
            spec.initializationOptions = Self.replacing(options, "${npmRoot}", with: npmRoot)
        }
        try Task.checkCancellation()
        let channel = try ProcessChannel(host.launch("sh -c " + quote(spec.launchScript), in: root), label: "LSP · " + spec.id)
        let server = LanguageServer(spec: spec, root: root, connection: LSPConnection(channel: channel))
        // What the server says on standard error, kept for when it doesn't start.
        Task { [weak server] in
            for await text in channel.diagnostics { await server?.remember(text) }
        }
        do {
            try await withTaskCancellationHandler {
                try await server.initialize()
                try Task.checkCancellation()
            } onCancel: { channel.close() }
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
        (diagnostics, diagnosticSink) = AsyncStream.makeStream(of: DiagnosticReport.self)
    }

    private func initialize() async throws {
        let rootURI = Self.uri(root)
        if let settings = spec.settings {
            let filled = Self.fill(settings, root: root, rootURI: rootURI)
            await connection.onConfiguration { _ in filled }
        }
        capabilities = try await connection.request("initialize", .object([
            "processId": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": .object(["name": .string("AI Studio")]),
            "rootUri": .string(rootURI), "rootPath": .string(root),
            "initializationOptions": spec.initializationOptions ?? .null,
            "workspaceFolders": .array([.object(["uri": .string(rootURI), "name": .string((root as NSString).lastPathComponent)])]),
            "capabilities": .object([
                "textDocument": .object([
                    "callHierarchy": .object(["dynamicRegistration": .bool(false)]),
                    "typeHierarchy": .object(["dynamicRegistration": .bool(false)]),
                    "inlayHint": .object(["dynamicRegistration": .bool(false)]),
                    "synchronization": .object(["didSave": .bool(true)]),
                    "completion": .object([
                        "completionItem": .object([
                            "snippetSupport": .bool(true), "documentationFormat": .array([.string("markdown"), .string("plaintext")]),
                            "deprecatedSupport": .bool(true), "tagSupport": .object(["valueSet": .array([.number(1)])]),
                            "preselectSupport": .bool(true), "labelDetailsSupport": .bool(true), "insertReplaceSupport": .bool(true),
                            "commitCharactersSupport": .bool(true),
                            "resolveSupport": .object(["properties": .array([.string("documentation"), .string("detail"), .string("additionalTextEdits")])]),
                        ]),
                        "contextSupport": .bool(true),
                        "completionList": .object(["itemDefaults": .array([.string("editRange"), .string("insertTextFormat"), .string("data"), .string("commitCharacters")])]),
                    ]),
                    "signatureHelp": .object([
                        "signatureInformation": .object([
                            "documentationFormat": .array([.string("markdown"), .string("plaintext")]),
                            "parameterInformation": .object(["labelOffsetSupport": .bool(true)]), "activeParameterSupport": .bool(true),
                        ]),
                        "contextSupport": .bool(true),
                    ]),
                    "hover": .object(["contentFormat": .array([.string("plaintext"), .string("markdown")])]),
                    "codeAction": .object(["codeActionLiteralSupport": .object(["codeActionKind": .object(["valueSet": .array(
                        ["quickfix", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite", "source", "source.organizeImports"].map { .string($0) }
                    )])])]),
                    "declaration": .object(["linkSupport": .bool(false)]),
                    "definition": .object(["linkSupport": .bool(false)]),
                    "documentSymbol": .object(["hierarchicalDocumentSymbolSupport": .bool(true)]),
                    "publishDiagnostics": .object(["relatedInformation": .bool(false), "versionSupport": .bool(true)]),
                    "diagnostic": .object(["dynamicRegistration": .bool(false)]),
                ]),
                "workspace": .object(["workspaceFolders": .bool(true), "configuration": .bool(true), "applyEdit": .bool(true),
                                      "diagnostics": .object(["refreshSupport": .bool(true)])]),
                "window": .object(["workDoneProgress": .bool(true)]),
            ]),
        ]), timeout: .seconds(120))["capabilities"] ?? .null
        let triggers = capabilities["completionProvider"]?["triggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if !triggers.isEmpty { triggerCharacters = Set(triggers) }
        signatureTriggers = Set(capabilities["signatureHelpProvider"]?["triggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            .union(capabilities["signatureHelpProvider"]?["retriggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        await connection.notify("initialized", .object([:]))
        let sink = diagnosticSink
        Task { [connection] in
            for await note in connection.notifications {
                if note.method == "language/status", let type = note.params["type"]?.stringValue {
                    self.status(type, note.params["message"]?.stringValue ?? "")
                    continue
                }
                if note.method == "$/progress", let token = note.params["token"].flatMap({ $0.stringValue ?? $0.intValue.map(String.init) }), let kind = note.params["value"]?["kind"]?.stringValue {
                    self.progress(token, kind: kind, title: note.params["value"]?["title"]?.stringValue)
                    continue
                }
                // Vue's server asks tsserver through the editor: [[id, command, arguments]], answered [[id, body]].
                if note.method == "tsserver/request" {
                    self.relay(note.params)
                    continue
                }
                // A server that has imported the project, as Kotlin's, asks for its problems to be pulled again.
                if note.method == "workspace/diagnostic/refresh" {
                    self.pullAll()
                    continue
                }
                guard note.method == "textDocument/publishDiagnostics", let uri = note.params["uri"]?.stringValue else { continue }
                let path = Self.path(uri)
                guard let raw = note.params["diagnostics"]?.arrayValue, documents[path] != nil else { continue }
                let version = note.params["version"]?.intValue
                if version == nil, pullsDiagnostics {
                    // Open, change, save and refresh already request the current snapshot.
                    continue
                }
                if let report = documents[path]?.report(path: path, version: version, items: raw.compactMap(Self.diagnostic)) {
                    pendingPush.removeValue(forKey: path)?.cancel()
                    if version != nil {
                        pulls.removeValue(forKey: path)?.cancel()
                        sink.yield(report)
                    } else {
                        // Push-only servers can send several intermediate lists for a single edit.
                        pendingPush[path] = Task {
                            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                            guard !Task.isCancelled, documents[path]?.revision == report.revision else { return }
                            pendingPush[path] = nil
                            sink.yield(report)
                        }
                    }
                }
            }
            cancelPendingPushes()
            sink.finish()
        }
    }

    /// Answers Vue's `tsserver/request`: the TypeScript server's answer to the command, or nil.
    private var tsserver: (@Sendable (String, JSONValue) async -> JSONValue?)?

    public func onTSServerRequest(_ handler: @escaping @Sendable (String, JSONValue) async -> JSONValue?) {
        tsserver = handler
    }

    private func relay(_ params: JSONValue) {
        var request = params.arrayValue ?? []
        if let inner = request.first?.arrayValue { request = inner }
        guard request.count >= 2, let command = request[1].stringValue else { return }
        let id = request[0]
        let arguments = request.count > 2 ? request[2] : .null
        let handler = tsserver
        Task {
            let body = await handler?(command, arguments) ?? .null
            await connection.notify("tsserver/response", .array([.array([id, body])]))
        }
    }

    // MARK: Documents

    public func open(_ path: String, languageID: String, text: String, revision: UUID = UUID()) async {
        // Never reuse a version after closing and reopening a path.
        pendingPush.removeValue(forKey: path)?.cancel()
        nextVersion += 1
        documents[path] = DiagnosticDocument(version: nextVersion, revision: revision, text: text)
        await connection.notify("textDocument/didOpen", .object(["textDocument": .object([
            "uri": .string(Self.uri(path)), "languageId": .string(languageID), "version": .number(Double(nextVersion)), "text": .string(text),
        ])]))
        pull(path)
    }

    /// Whether the server gives problems when asked (`textDocument/diagnostic`) rather than sending them.
    private var pullsDiagnostics: Bool {
        guard let provider = capabilities["diagnosticProvider"] else { return false }
        return provider != .null && provider != .bool(false)
    }

    private func pull(_ path: String) {
        guard pullsDiagnostics, let version = documents[path]?.version else { return }
        pulls[path]?.cancel()
        pulls[path] = Task {
            guard let result = try? await connection.request("textDocument/diagnostic", .object(["textDocument": .object(["uri": .string(Self.uri(path))])]), timeout: .seconds(60)),
                  !Task.isCancelled, result["kind"]?.stringValue != "unchanged",
                  let raw = result["items"]?.arrayValue,
                  let report = documents[path]?.report(path: path, version: version, items: raw.compactMap(Self.diagnostic)) else { return }
            diagnosticSink.yield(report)
        }
    }

    /// Pulls every open file's problems again.
    private func pullAll() {
        for path in documents.keys { pull(path) }
    }

    /// The whole new text: servers take full syncs, and files are small enough.
    public func change(_ path: String, text: String, revision: UUID = UUID()) async {
        guard documents[path] != nil else { return }
        pendingPush.removeValue(forKey: path)?.cancel()
        nextVersion += 1
        let version = nextVersion
        documents[path] = DiagnosticDocument(version: version, revision: revision, text: text)
        await connection.notify("textDocument/didChange", .object([
            "textDocument": .object(["uri": .string(Self.uri(path)), "version": .number(Double(version))]),
            "contentChanges": .array([.object(["text": .string(text)])]),
        ]))
        pull(path)
    }

    public func save(_ path: String) async {
        guard let document = documents[path] else { return }
        var params: [String: JSONValue] = ["textDocument": .object(["uri": .string(Self.uri(path))])]
        if capabilities["textDocumentSync"]?["save"]?["includeText"] == .bool(true) { params["text"] = .string(document.text) }
        await connection.notify("textDocument/didSave", .object(params))
        pull(path)
    }

    public func close(_ path: String) async {
        pendingPush.removeValue(forKey: path)?.cancel()
        guard documents.removeValue(forKey: path) != nil else { return }
        pulls.removeValue(forKey: path)?.cancel()
        await connection.notify("textDocument/didClose", .object(["textDocument": .object(["uri": .string(Self.uri(path))])]))
    }

    public var openPaths: Set<String> { Set(documents.keys) }

    // MARK: Questions

    public func completion(_ path: String, at position: LSPPosition) async throws -> [LSPCompletion] {
        try await completionList(path, at: position).items
    }

    /// The completions at a position, and whether the list is incomplete — asked again as typing goes on. A
    /// character typed that the server named starts it with that character as its trigger.
    public func completionList(_ path: String, at position: LSPPosition, trigger: String? = nil) async throws -> (items: [LSPCompletion], isIncomplete: Bool) {
        var parameters = Self.at(path, position)
        if case .object(var fields) = parameters {
            fields["context"] = trigger.map { .object(["triggerKind": .number(2), "triggerCharacter": .string($0)]) } ?? .object(["triggerKind": .number(1)])
            parameters = .object(fields)
        }
        let result = try await connection.request("textDocument/completion", parameters)
        let defaults = result["itemDefaults"]
        // In the server's order of relevance: its `sortText`, else the label; the answer itself is in no order.
        let items = (result.arrayValue ?? result["items"]?.arrayValue ?? []).enumerated()
            .map { (key: $1["sortText"]?.stringValue ?? $1["label"]?.stringValue ?? "", index: $0, item: $1) }
            .sorted { ($0.key, $0.index) < ($1.key, $1.index) }
            .map(\.item)
        let all = capabilities["completionProvider"]?["allCommitCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let found = items.compactMap { item -> LSPCompletion? in
            var completion = Self.completion(item, defaults: defaults)
            if completion?.commitCharacters.isEmpty == true { completion?.commitCharacters = defaults?["commitCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? all }
            return completion
        }
        return (found, result["isIncomplete"] == .bool(true))
    }

    /// The item with what the server left out at first — its documentation, the import it needs — filled in.
    public func resolve(_ item: LSPCompletion) async -> LSPCompletion? {
        guard resolvesCompletions, item.raw != .null,
              let answer = try? await connection.request("completionItem/resolve", item.raw, timeout: .seconds(5)) else { return nil }
        return Self.completion(answer, defaults: nil, keeping: item)
    }

    static func completion(_ item: JSONValue, defaults: JSONValue?, keeping earlier: LSPCompletion? = nil) -> LSPCompletion? {
        // clangd marks completions that add an #include with a bullet, and pads the others to line up.
        guard let raw = item["label"]?.stringValue else { return nil }
        let label = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "•")))
        let edit = item["textEdit"]
        let text = edit?["newText"]?.stringValue ?? item["textEditText"]?.stringValue ?? item["insertText"]?.stringValue ?? label
        // An insert-and-replace edit: the part before the cursor, as VS Code does unless told otherwise.
        let editRange = defaults?["editRange"]
        let range = (edit?["range"] ?? edit?["insert"]).flatMap(range) ?? earlier?.replaces
            ?? (editRange?["insert"] ?? editRange).flatMap(range)
        var completion = LSPCompletion(label: label, detail: item["detail"]?.stringValue ?? earlier?.detail,
                                       documentation: Self.text(item["documentation"]) ?? earlier?.documentation,
                                       insert: text, replaces: range, kind: item["kind"]?.intValue ?? earlier?.kind ?? 1)
        completion.extraEdits = (item["additionalTextEdits"]?.arrayValue ?? []).compactMap { edit in
            guard let range = edit["range"].flatMap(Self.range), let text = edit["newText"]?.stringValue else { return nil }
            return LSPTextEdit(range: range, text: text)
        }
        completion.filterText = item["filterText"]?.stringValue ?? earlier?.filterText
        completion.commitCharacters = item["commitCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? earlier?.commitCharacters ?? []
        completion.isSnippet = (item["insertTextFormat"]?.intValue ?? defaults?["insertTextFormat"]?.intValue) == 2 || (earlier?.isSnippet ?? false)
        completion.preselect = item["preselect"] == .bool(true)
        completion.deprecated = item["deprecated"] == .bool(true) || (item["tags"]?.arrayValue ?? []).contains(.number(1))
        let details = [item["labelDetails"]?["detail"]?.stringValue, item["labelDetails"]?["description"]?.stringValue].compactMap { $0 }
        completion.labelDetail = details.isEmpty ? earlier?.labelDetail : details.joined(separator: "  ")
        var kept = item
        // Data the list gave every item goes with it when it is resolved.
        if case .object(var fields) = kept, fields["data"] == nil, let data = defaults?["data"] {
            fields["data"] = data
            kept = .object(fields)
        }
        completion.raw = kept
        return completion
    }

    /// The parameters of the call at the position, when the server knows them.
    public func signatureHelp(_ path: String, at position: LSPPosition, trigger: String?) async throws -> LSPSignatureHelp? {
        guard capabilities["signatureHelpProvider"] != nil, capabilities["signatureHelpProvider"] != .null else { return nil }
        var parameters = Self.at(path, position)
        if case .object(var fields) = parameters {
            fields["context"] = .object(["triggerKind": .number(trigger == nil ? 1 : 2), "isRetrigger": .bool(false)]
                .merging(trigger.map { ["triggerCharacter": JSONValue.string($0)] } ?? [:]) { a, _ in a })
            parameters = .object(fields)
        }
        let result = try await connection.request("textDocument/signatureHelp", parameters, timeout: .seconds(5))
        let signatures: [LSPSignatureHelp.Signature] = (result["signatures"]?.arrayValue ?? []).compactMap { signature in
            guard let label = signature["label"]?.stringValue else { return nil }
            let utf16 = label.utf16.count
            let places: [Range<Int>] = (signature["parameters"]?.arrayValue ?? []).compactMap { parameter in
                if let pair = parameter["label"]?.arrayValue, pair.count == 2, let start = pair[0].intValue, let end = pair[1].intValue, start <= end, end <= utf16 {
                    return start..<end
                }
                guard let name = parameter["label"]?.stringValue, let found = label.range(of: name) else { return nil }
                let start = label.utf16.distance(from: label.utf16.startIndex, to: found.lowerBound)
                return start..<(start + name.utf16.count)
            }
            return LSPSignatureHelp.Signature(label: label, documentation: Self.text(signature["documentation"]), parameters: places)
        }
        guard !signatures.isEmpty else { return nil }
        let active = min(max(result["activeSignature"]?.intValue ?? 0, 0), signatures.count - 1)
        let parameter = result["signatures"]?.arrayValue?[active]["activeParameter"]?.intValue ?? result["activeParameter"]?.intValue ?? 0
        return LSPSignatureHelp(signatures: signatures, active: active, activeParameter: parameter)
    }

    /// The hover's text, plain or Markdown.
    public func hover(_ path: String, at position: LSPPosition) async throws -> String? {
        let result = try await connection.request("textDocument/hover", Self.at(path, position))
        let text = Self.text(result["contents"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    public enum Relation: Sendable, CaseIterable {
        case callers, callees, parents, children

        var calls: Bool { self == .callers || self == .callees }
        var method: String {
            switch self {
            case .callers: "callHierarchy/incomingCalls"
            case .callees: "callHierarchy/outgoingCalls"
            case .parents: "typeHierarchy/supertypes"
            case .children: "typeHierarchy/subtypes"
            }
        }
    }

    public struct HierarchyItem: Sendable {
        public let name: String
        public let location: LSPLocation
        fileprivate let raw: JSONValue

        init?(_ item: JSONValue) {
            guard let name = item["name"]?.stringValue, let uri = item["uri"]?.stringValue,
                  let range = LanguageServer.range(item["selectionRange"] ?? item["range"] ?? .null) else { return nil }
            self.name = name
            location = LSPLocation(path: LanguageServer.path(uri), range: range)
            raw = item
        }
    }

    public func roots(_ path: String, at position: LSPPosition, relation: Relation) async throws -> [HierarchyItem]? {
        let key = relation.calls ? "callHierarchyProvider" : "typeHierarchyProvider"
        guard let provider = capabilities[key], provider != .bool(false), provider != .null else { return nil }
        let method = relation.calls ? "textDocument/prepareCallHierarchy" : "textDocument/prepareTypeHierarchy"
        let result = try await connection.request(method, Self.at(path, position))
        return result.arrayValue?.compactMap(HierarchyItem.init) ?? []
    }

    public func related(to item: HierarchyItem, by relation: Relation) async throws -> [HierarchyItem] {
        let result = try await connection.request(relation.method, .object(["item": item.raw]))
        return Self.relatedItems(result, by: relation)
    }

    static func relatedItems(_ result: JSONValue, by relation: Relation) -> [HierarchyItem] {
        (result.arrayValue ?? []).compactMap { entry in
            if !relation.calls { return HierarchyItem(entry) }
            return entry[relation == .callers ? "from" : "to"].flatMap(HierarchyItem.init)
        }
    }

    public var findsDeclarations: Bool { capabilities["declarationProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }

    public func declaration(_ path: String, at position: LSPPosition) async throws -> [LSPLocation] {
        Self.locations(try await connection.request("textDocument/declaration", Self.at(path, position)))
    }

    public func definition(_ path: String, at position: LSPPosition) async throws -> [LSPLocation] {
        Self.locations(try await connection.request("textDocument/definition", Self.at(path, position)))
    }

    public func highlights(_ path: String, at position: LSPPosition) async throws -> [LSPRange]? {
        guard let provider = capabilities["documentHighlightProvider"], provider != .null, provider != .bool(false) else { return nil }
        let result = try await connection.request("textDocument/documentHighlight", Self.at(path, position))
        return result.arrayValue?.compactMap { $0["range"].flatMap(Self.range) } ?? []
    }

    /// Where the symbol at a position is used, with its declaration: Find Usages.
    public func references(_ path: String, at position: LSPPosition) async throws -> [LSPLocation] {
        var params = Self.at(path, position)
        if case .object(var fields) = params {
            fields["context"] = .object(["includeDeclaration": .bool(true)])
            params = .object(fields)
        }
        let result = try await connection.request("textDocument/references", params, timeout: .seconds(60))
        return Self.locations(result)
    }

    /// The implementations of an interface, protocol or abstract method at a position.
    public func implementation(_ path: String, at position: LSPPosition) async throws -> [LSPLocation] {
        Self.locations(try await connection.request("textDocument/implementation", Self.at(path, position), timeout: .seconds(30)))
    }

    public var findsReferences: Bool { capabilities["referencesProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }
    public var findsImplementations: Bool { capabilities["implementationProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }

    /// The file's symbols — types, functions, properties — flattened in order, each with its container.
    public func documentSymbols(_ path: String) async throws -> [LSPSymbol] {
        let result = try await connection.request("textDocument/documentSymbol", .object(["textDocument": .object(["uri": .string(Self.uri(path))])]))
        var found: [LSPSymbol] = []
        func walk(_ items: [JSONValue], container: String?) {
            for item in items {
                guard let name = item["name"]?.stringValue else { continue }
                // DocumentSymbol has a range of its own; SymbolInformation a location.
                let range = Self.range(item["selectionRange"] ?? item["range"] ?? item["location"]?["range"] ?? .null)
                let file = item["location"]?["uri"]?.stringValue.map(Self.path) ?? path
                if let range {
                    found.append(LSPSymbol(name: name, kind: item["kind"]?.intValue ?? 0, container: container ?? item["containerName"]?.stringValue,
                                           location: LSPLocation(path: file, range: range)))
                }
                walk(item["children"]?.arrayValue ?? [], container: name)
            }
        }
        walk(result.arrayValue ?? [], container: nil)
        return found
    }

    /// Symbols across the project matching a query, as the server finds them.
    public func workspaceSymbols(_ query: String) async throws -> [LSPSymbol] {
        let result = try await connection.request("workspace/symbol", .object(["query": .string(query)]), timeout: .seconds(30))
        return (result.arrayValue ?? []).compactMap { item in
            guard let name = item["name"]?.stringValue, let uri = item["location"]?["uri"]?.stringValue else { return nil }
            // A WorkspaceSymbol may leave its range for resolving later: the file's start then.
            let range = Self.range(item["location"]?["range"] ?? .null) ?? LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 0))
            return LSPSymbol(name: name, kind: item["kind"]?.intValue ?? 0, container: item["containerName"]?.stringValue,
                             location: LSPLocation(path: Self.path(uri), range: range))
        }
    }

    public var findsWorkspaceSymbols: Bool { capabilities["workspaceSymbolProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }

    /// Location or LocationLink results, one or a list.
    static func locations(_ result: JSONValue) -> [LSPLocation] {
        let list = result.arrayValue ?? (result == .null ? [] : [result])
        return list.compactMap { item in
            guard let uri = (item["uri"] ?? item["targetUri"])?.stringValue,
                  let range = Self.range(item["range"] ?? item["targetSelectionRange"] ?? .null) else { return nil }
            return LSPLocation(path: Self.path(uri), range: range)
        }
    }

    /// The edits that format the whole file, as the language's formatter would.
    public func format(_ path: String, tabSize: Int, insertSpaces: Bool) async throws -> [LSPTextEdit] {
        let result = try await connection.request("textDocument/formatting", .object([
            "textDocument": .object(["uri": .string(Self.uri(path))]),
            "options": .object(["tabSize": .number(Double(tabSize)), "insertSpaces": .bool(insertSpaces)]),
        ]), timeout: .seconds(60))
        return (result.arrayValue ?? []).compactMap(Self.edit)
    }

    public var formats: Bool { capabilities["documentFormattingProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }

    public func inlayHints(_ path: String, end: LSPPosition) async throws -> [Int: [String]] {
        guard let provider = capabilities["inlayHintProvider"], provider != .bool(false), provider != .null else { return [:] }
        let value = try await connection.request("textDocument/inlayHint", .object([
            "textDocument": .object(["uri": .string(Self.uri(path))]),
            "range": .object([
                "start": .object(["line": .number(0), "character": .number(0)]),
                "end": .object(["line": .number(Double(end.line)), "character": .number(Double(end.character))])
            ])
        ]), timeout: .seconds(8))
        var result: [Int: [String]] = [:]
        for item in value.arrayValue ?? [] {
            guard let line = item["position"]?["line"]?.intValue, let label = item["label"] else { continue }
            let string = label.stringValue ?? label.arrayValue?.compactMap { $0["value"]?.stringValue }.joined() ?? ""
            if !string.isEmpty { result[line, default: []].append(string) }
        }
        return result
    }
    public var renames: Bool { capabilities["renameProvider"].map { $0 != .bool(false) && $0 != .null } ?? false }

    /// Renames the symbol at a position everywhere the server knows it: the edits by file path.
    public func rename(_ path: String, at position: LSPPosition, to name: String) async throws -> [String: [LSPTextEdit]] {
        var params = Self.at(path, position)
        if case .object(var fields) = params {
            fields["newName"] = .string(name)
            params = .object(fields)
        }
        let result = try await connection.request("textDocument/rename", params, timeout: .seconds(60))
        return Self.workspaceEdit(result)
    }

    /// Fixes and refactorings for a range, given the problems there; quick fixes first.
    public func codeActions(_ path: String, range: LSPRange, problems: [LSPDiagnostic], only: [String] = []) async throws -> [LSPCodeAction] {
        func position(_ value: LSPPosition) -> JSONValue { .object(["line": .number(Double(value.line)), "character": .number(Double(value.character))]) }
        func rangeJSON(_ value: LSPRange) -> JSONValue { .object(["start": position(value.start), "end": position(value.end)]) }
        let diagnostics: [JSONValue] = problems.map { problem in
            var item: [String: JSONValue] = ["range": rangeJSON(problem.range), "severity": .number(Double(problem.severity.rawValue)), "message": .string(problem.message)]
            if let source = problem.source { item["source"] = .string(source) }
            if let code = problem.code { item["code"] = code }
            return .object(item)
        }
        var context: [String: JSONValue] = ["diagnostics": .array(diagnostics)]
        if !only.isEmpty { context["only"] = .array(only.map(JSONValue.string)) }
        let result = try await connection.request("textDocument/codeAction", .object([
            "textDocument": .object(["uri": .string(Self.uri(path))]), "range": rangeJSON(range),
            "context": .object(context),
        ]), timeout: .seconds(30))
        let actions: [LSPCodeAction] = (result.arrayValue ?? []).compactMap { item in
            guard item["disabled"] == nil, let title = item["title"]?.stringValue else { return nil }
            // A bare Command, or a CodeAction with an edit and maybe a command.
            if item["command"]?.stringValue != nil {
                return LSPCodeAction(title: title, kind: nil, isPreferred: false, edits: [:], command: item)
            }
            return LSPCodeAction(title: title, kind: item["kind"]?.stringValue, isPreferred: item["isPreferred"] == .bool(true),
                                 edits: Self.workspaceEdit(item["edit"] ?? .null), command: item["command"])
        }
        return actions.sorted { ($0.kind?.hasPrefix("quickfix") == true ? 0 : 1, $0.isPreferred ? 0 : 1) < ($1.kind?.hasPrefix("quickfix") == true ? 0 : 1, $1.isPreferred ? 0 : 1) }
    }

    /// Runs a command of the server's own (`workspace/executeCommand`) and gives its result.
    public func execute(_ name: String, _ arguments: [JSONValue] = [], timeout: Duration = .seconds(60)) async throws -> JSONValue {
        try await connection.request("workspace/executeCommand", .object(["command": .string(name), "arguments": .array(arguments)]), timeout: timeout)
    }

    // MARK: Readiness

    /// What JDT LS last said of itself (`language/status`): "Starting", "ProjectStatus", "ServiceReady", "Error"…
    public private(set) var lastStatus: (type: String, message: String)?
    private var readyWaiters: [CheckedContinuation<Void, any Error>] = []
    private var isReady = false

    private func status(_ type: String, _ message: String) {
        lastStatus = (type, message)
        if type == "ServiceReady" {
            isReady = true
            for waiter in readyWaiters { waiter.resume() }
            readyWaiters = []
        } else if type == "Error" {
            for waiter in readyWaiters { waiter.resume(throwing: LSPError(message)) }
            readyWaiters = []
        }
    }

    /// Waits until a server that reports its state, as JDT LS does, has imported the project.
    public func waitUntilReady(timeout: Duration) async throws {
        if isReady { return }
        let expiry = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.status("Error", String(localized: "The language server didn’t finish importing the project in time."))
        }
        defer { expiry.cancel() }
        try await withCheckedThrowingContinuation { readyWaiters.append($0) }
    }

    /// Work the server reports (`$/progress`) under way, by token, with its title; and the titles of work done.
    private var working: [String: String] = [:]
    private var finished: Set<String> = []
    private var progressWaiters: [CheckedContinuation<Void, Never>] = []

    private func progress(_ token: String, kind: String, title: String?) {
        switch kind {
        case "begin": working[token] = title ?? ""
        case "end": if let title = working.removeValue(forKey: token) { finished.insert(title) }
        default: return
        }
        for waiter in progressWaiters { waiter.resume() }
        progressWaiters = []
    }

    /// Waits until the server has finished work it reports under `title` — Kotlin's server says "Importing" — and
    /// has no other work under way for a moment, as indexing what it imported.
    public func waitUntilFinished(_ title: String, timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if finished.contains(title), working.isEmpty {
                // Quiet for a second: one piece of work often starts as another ends.
                try await Task.sleep(for: .seconds(1))
                if working.isEmpty { return }
                continue
            }
            guard ContinuousClock.now < deadline else {
                throw LSPError(String(localized: "The language server didn’t finish importing the project in time."))
            }
            // Woken by the next progress, or after a while to look at the clock.
            let tick = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                await self?.wakeProgressWaiters()
            }
            await withCheckedContinuation { progressWaiters.append($0) }
            tick.cancel()
        }
    }

    private func wakeProgressWaiters() {
        for waiter in progressWaiters { waiter.resume() }
        progressWaiters = []
    }

    /// Runs a code action's command on the server; its edits come back through `workspace/applyEdit`.
    public func run(_ command: JSONValue) async throws {
        guard let name = command["command"]?.stringValue else { return }
        _ = try await connection.request("workspace/executeCommand", .object(["command": .string(name), "arguments": command["arguments"] ?? .array([])]), timeout: .seconds(60))
    }

    /// Edits the server asks the editor to make (`workspace/applyEdit`), by file path; answered true when done.
    public func onApplyEdit(_ handler: @escaping @Sendable ([String: [LSPTextEdit]]) async -> Bool) async {
        await connection.onApplyEdit { edit in await handler(Self.workspaceEdit(edit)) }
    }

    /// A WorkspaceEdit's text edits by file path: `changes`, or `documentChanges`.
    static func workspaceEdit(_ value: JSONValue) -> [String: [LSPTextEdit]] {
        var edits: [String: [LSPTextEdit]] = [:]
        if let changes = value["changes"]?.objectValue {
            for (uri, list) in changes { edits[path(uri), default: []] += (list.arrayValue ?? []).compactMap(edit) }
        }
        for change in value["documentChanges"]?.arrayValue ?? [] {
            guard let uri = change["textDocument"]?["uri"]?.stringValue else { continue }
            edits[path(uri), default: []] += (change["edits"]?.arrayValue ?? []).compactMap(edit)
        }
        return edits
    }

    static func edit(_ value: JSONValue) -> LSPTextEdit? {
        guard let range = value["range"].flatMap(range), let text = value["newText"]?.stringValue else { return nil }
        return LSPTextEdit(range: range, text: text)
    }

    private func cancelPendingPushes() {
        for task in pendingPush.values { task.cancel() }
        pendingPush.removeAll()
    }

    private var stopping: Task<Void, Never>?
    public func stop() async {
        if let stopping { await stopping.value; return }
        let task = Task { await self.shutdownServer() }
        stopping = task
        await task.value
    }

    private func shutdownServer() async {
        cancelPendingPushes()
        documents.removeAll()
        for pull in pulls.values { pull.cancel() }
        pulls.removeAll()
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
                             message: message, source: value["source"]?.stringValue, code: value["code"])
    }

    /// MarkupContent, a MarkedString, a list of them, or plain text.
    static func text(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.stringValue { return text }
        if let text = value["value"]?.stringValue { return text }
        if let list = value.arrayValue { return list.compactMap { text($0) }.joined(separator: "\n\n") }
        return nil
    }

    /// The settings with the project root put in.
    static func replacing(_ value: JSONValue, _ placeholder: String, with text: String) -> JSONValue {
        switch value {
        case .string(let string): .string(string.replacingOccurrences(of: placeholder, with: text))
        case .array(let items): .array(items.map { replacing($0, placeholder, with: text) })
        case .object(let fields): .object(fields.mapValues { replacing($0, placeholder, with: text) })
        default: value
        }
    }

    static func fill(_ value: JSONValue, root: String, rootURI: String) -> JSONValue {
        switch value {
        case .string(let text): .string(text.replacingOccurrences(of: "${rootURI}", with: rootURI).replacingOccurrences(of: "${root}", with: root))
        case .array(let items): .array(items.map { fill($0, root: root, rootURI: rootURI) })
        case .object(let fields): .object(fields.mapValues { fill($0, root: root, rootURI: rootURI) })
        default: value
        }
    }

    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
