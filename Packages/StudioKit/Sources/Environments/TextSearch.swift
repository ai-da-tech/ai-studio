import Foundation

/// A line of a project's file with what Find in Files looked for.
public struct TextMatch: Sendable, Hashable, Identifiable {
    public let root: String
    public let path: String
    /// One-based.
    public let line: Int
    /// The line, trimmed and cut to a couple of thousand characters.
    public let text: String

    public init(root: String, path: String, line: Int, text: String) {
        self.root = root
        self.path = path
        self.line = line
        self.text = text
    }

    public var id: String { "\(root)\u{1F}\(path)\u{1F}\(line)" }
    public var file: IndexedFile { IndexedFile(root: root, path: path) }
}

/// Find in Files: text in the files of a project's folders, as `git grep` finds it — what git tracks and the
/// untracked it doesn't ignore — else `grep` outside `.git`, `node_modules` and build folders.
public enum TextSearch {
    public struct Options: Sendable, Hashable {
        public var matchCase = false
        public var wholeWords = false
        public var regularExpression = false
        /// File names to keep to, such as `*.swift`, `*.go, *.dart`; empty for all.
        public var files = ""

        public init(matchCase: Bool = false, wholeWords: Bool = false, regularExpression: Bool = false, files: String = "") {
            self.matchCase = matchCase
            self.wholeWords = wholeWords
            self.regularExpression = regularExpression
            self.files = files
        }

        var patterns: [String] {
            files.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init).filter { !$0.isEmpty }
        }
    }

    /// The most lines read from one folder.
    public static let limit = 2000

    /// The command finding `query` in a folder.
    static func command(_ query: String, options: Options) -> String {
        var flags = ["-n", "-I"]
        if !options.matchCase { flags.append("-i") }
        if options.wholeWords { flags.append("-w") }
        flags.append(options.regularExpression ? "-E" : "-F")
        let pattern = "-e " + Shell.quote(query)
        let globs = options.patterns
        // git's `*` crosses folders; a bare name, such as Makefile, is looked for in every folder too.
        let gitPaths = globs.map { $0.contains("*") ? " " + Shell.quote($0) : " " + Shell.quote($0) + " " + Shell.quote("*/" + $0) }.joined()
        let grepIncludes = globs.map { "--include=" + Shell.quote($0) }.joined(separator: " ")
        let excluded = [".git", "node_modules", ".build", "build", ".dart_tool"].map { "--exclude-dir=" + $0 }.joined(separator: " ")
        let flagList = flags.joined(separator: " ")
        return """
            if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
            git -c core.quotePath=false grep -z --untracked --no-color \(flagList) \(pattern) --\(gitPaths) 2>/dev/null; \
            else grep -r --null \(flagList) \(excluded) \(grepIncludes) \(pattern) . 2>/dev/null | sed 's|^\\./||'; fi | head -n \(limit)
            """
    }

    /// Lines of `git grep -z -n` (`path\0line\0text`) or `grep --null -n` (`path\0line:text`).
    static func parse(_ output: String, root: String) -> [TextMatch] {
        output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let nul = line.firstIndex(of: "\0") else { return nil }
            let path = String(line[..<nul])
            let rest = line[line.index(after: nul)...]
            guard let separator = rest.firstIndex(where: { $0 == "\0" || $0 == ":" }), let number = Int(rest[..<separator]) else { return nil }
            var text = rest[rest.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if text.count > 2000 { text = String(text.prefix(2000)) + "…" }
            return TextMatch(root: root, path: path, line: number, text: text)
        }
    }

    /// `query` in a folder.
    public static func search(_ query: String, options: Options = Options(), in root: String, on host: any ProjectHost) async throws -> [TextMatch] {
        guard !query.isEmpty else { return [] }
        let output = try await host.run(command(query, options: options), in: root, timeout: .seconds(60)).output
        return parse(output, root: root)
    }

    /// `query` in every folder, read at once, in the folders' order; a folder that fails finds nothing.
    public static func search(_ query: String, options: Options = Options(), in roots: [String], on host: any ProjectHost) async -> [TextMatch] {
        await withTaskGroup(of: (Int, [TextMatch]).self) { group in
            for (index, root) in roots.enumerated() {
                group.addTask { (index, (try? await search(query, options: options, in: root, on: host)) ?? []) }
            }
            var found = [[TextMatch]](repeating: [], count: roots.count)
            for await (index, matches) in group { found[index] = matches }
            return found.flatMap { $0 }
        }
    }

    /// A long line from a little before where `query` first is, so what was found shows.
    public static func excerpt(of query: String, in text: String, options: Options, lead: Int = 40) -> String {
        guard let first = ranges(of: query, in: text, options: options).first,
              text.distance(from: text.startIndex, to: first.lowerBound) > lead * 2 else { return text }
        return "…" + text[text.index(first.lowerBound, offsetBy: -lead)...]
    }

    /// Where `query` is in `text`, for showing it: the ranges, case and words as `options` say.
    public static func ranges(of query: String, in text: String, options: Options) -> [Range<String.Index>] {
        guard !query.isEmpty else { return [] }
        var pattern = options.regularExpression ? query : NSRegularExpression.escapedPattern(for: query)
        if options.wholeWords { pattern = "\\b(?:\(pattern))\\b" }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options.matchCase ? [] : [.caseInsensitive]) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            match.range.length > 0 ? Range(match.range, in: text) : nil
        }
    }
}
