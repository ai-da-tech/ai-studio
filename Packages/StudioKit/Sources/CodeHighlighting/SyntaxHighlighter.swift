import Foundation
import SwiftTreeSitter
import TreeSitterGo
import TreeSitterJSON
import TreeSitterMarkdown
import TreeSitterRust
import TreeSitterSwift
import TreeSitterTSX
import TreeSitterTypeScript

/// What a stretch of code is, for its colour: tree-sitter's capture names, folded into the kinds a theme colours.
public enum SyntaxToken: String, Sendable, CaseIterable {
    case keyword, string, comment, number, type, function, property, constant, attribute, `operator`, punctuation
    case heading, emphasis, link

    /// The token for a highlights query capture such as `function.method` or `string.special`; nil for captures
    /// left in the text colour, such as plain `variable`.
    public init?(capture: String) {
        let parts = capture.split(separator: ".").map(String.init)
        switch parts.first {
        case "keyword", "conditional", "repeat", "include", "exception", "storageclass": self = .keyword
        case "string", "character", "escape": self = .string
        case "comment": self = .comment
        case "number", "float": self = .number
        case "boolean", "constant": self = parts.contains("builtin") || parts.first == "boolean" ? .keyword : .constant
        case "type", "constructor", "namespace", "module": self = .type
        case "function", "method": self = .function
        case "property", "field", "label": self = .property
        case "attribute", "annotation", "decorator": self = .attribute
        case "operator": self = .operator
        case "punctuation": self = .punctuation
        case "variable": if parts.contains("builtin") { self = .keyword } else if parts.contains("member") { self = .property } else { return nil }
        case "text", "markup":
            if parts.contains("title") || parts.contains("heading") { self = .heading }
            else if parts.contains("uri") || parts.contains("link") || parts.contains("reference") { self = .link }
            else if parts.contains("literal") || parts.contains("raw") { self = .string }
            else if parts.contains("emphasis") || parts.contains("strong") || parts.contains("italic") { self = .emphasis }
            else { return nil }
        default: return nil
        }
    }
}

/// A coloured stretch of a file, in UTF-16 offsets as `NSString` and `NSTextView` count them.
public struct SyntaxSpan: Sendable, Equatable {
    public let range: NSRange
    public let token: SyntaxToken
}

/// The languages AI Studio highlights.
public enum SyntaxLanguage: String, Sendable, CaseIterable {
    case swift, go, rust, typescript, tsx, json, markdown

    /// The language of a file by its extension; JavaScript reads as TSX, a superset of it.
    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "swift": self = .swift
        case "go": self = .go
        case "rs": self = .rust
        case "ts", "mts", "cts": self = .typescript
        case "tsx", "js", "jsx", "mjs", "cjs": self = .tsx
        case "json", "jsonc", "xcstrings", "code-workspace": self = .json
        case "md", "markdown": self = .markdown
        default: return nil
        }
    }

    fileprivate func configuration() throws -> LanguageConfiguration {
        let (language, name, bundle): (OpaquePointer, String, String) = switch self {
        case .swift: (tree_sitter_swift(), "Swift", "TreeSitterSwift_TreeSitterSwift")
        case .go: (tree_sitter_go(), "Go", "TreeSitterGo_TreeSitterGo")
        case .rust: (tree_sitter_rust(), "Rust", "TreeSitterRust_TreeSitterRust")
        case .typescript: (tree_sitter_typescript(), "TypeScript", "TreeSitterTypeScript_TreeSitterTypeScript")
        case .tsx: (tree_sitter_tsx(), "TSX", "TreeSitterTypeScript_TreeSitterTSX")
        case .json: (tree_sitter_json(), "JSON", "TreeSitterJSON_TreeSitterJSON")
        case .markdown: (tree_sitter_markdown(), "Markdown", "TreeSitterMarkdown_TreeSitterMarkdown")
        }
        guard let queries = Self.queriesFolder(bundle: bundle) else {
            throw HighlightingError.queriesNotFound(bundle)
        }
        // TypeScript's own highlights cover what it adds to JavaScript; the rest come from JavaScript's,
        // in the order tree-sitter-typescript's tree-sitter.json gives.
        let javaScriptFiles: [String] = switch self {
        case .typescript: ["highlights.scm"]
        case .tsx: ["highlights-jsx.scm", "highlights.scm"]
        default: []
        }
        guard !javaScriptFiles.isEmpty else {
            return try LanguageConfiguration(Language(language), name: name, queriesURL: queries)
        }
        guard let javaScript = Bundle.module.url(forResource: "javascript", withExtension: nil) else {
            throw HighlightingError.queriesNotFound("javascript")
        }
        var text = try String(contentsOf: queries.appending(path: "highlights.scm"), encoding: .utf8)
        for file in javaScriptFiles {
            text += "\n" + (try String(contentsOf: javaScript.appending(path: file), encoding: .utf8))
        }
        let grammar = Language(language)
        return LanguageConfiguration(grammar, name: name, queries: [.highlights: try Query(language: grammar, data: Data(text.utf8))])
    }

    /// The `queries` folder of a grammar's resource bundle. SwiftPM puts resource bundles in the app's
    /// Resources, or next to the test bundle or tool that runs; both are found by walking up from the file
    /// this code was loaded from.
    static func queriesFolder(bundle: String) -> URL? {
        var places = [Bundle.main.resourceURL].compactMap { $0 }
        var info = Dl_info()
        if dladdr(#dsohandle, &info) != 0, let path = info.dli_fname {
            var folder = URL(filePath: String(cString: path)).deletingLastPathComponent()
            for _ in 0..<5 {
                places += [folder, folder.appending(path: "Resources")]
                folder = folder.deletingLastPathComponent()
            }
        }
        for place in places {
            for inside in ["Contents/Resources/queries", "queries"] {
                let folder = place.appending(path: "\(bundle).bundle").appending(path: inside)
                if FileManager.default.fileExists(atPath: folder.appending(path: "highlights.scm").path) { return folder }
            }
        }
        return nil
    }
}

public enum HighlightingError: Error, Equatable {
    /// The grammar's resource bundle with its queries isn't where the app or tool runs.
    case queriesNotFound(String)
}

/// Parses files with tree-sitter and runs their highlights queries, off the main thread.
public actor SyntaxHighlighter {
    public static let shared = SyntaxHighlighter()

    private var configurations: [SyntaxLanguage: LanguageConfiguration] = [:]

    public init() {}

    /// The coloured stretches of `source`, in order; later ones are more specific where they overlap.
    public func spans(in source: String, language: SyntaxLanguage) throws -> [SyntaxSpan] {
        let configuration = try configuration(for: language)
        guard let query = configuration.queries[.highlights] else { return [] }
        let parser = Parser()
        try parser.setLanguage(configuration.language)
        guard let tree = parser.parse(source) else { return [] }
        return query.execute(in: tree)
            .resolve(with: .init(string: source))
            .highlights()
            .compactMap { highlight in SyntaxToken(capture: highlight.name).map { SyntaxSpan(range: highlight.range, token: $0) } }
    }

    private func configuration(for language: SyntaxLanguage) throws -> LanguageConfiguration {
        if let configuration = configurations[language] { return configuration }
        let configuration = try language.configuration()
        configurations[language] = configuration
        return configuration
    }
}
