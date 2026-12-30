import Foundation

/// A file of a project for Go to File: its repository's root and its path there.
public struct IndexedFile: Sendable, Hashable {
    public let root: String
    public let path: String

    public init(root: String, path: String) {
        self.root = root
        self.path = path
    }

    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
    public var repository: String { (root as NSString).lastPathComponent }
}

/// The files of a project's folders, as Go to File searches them.
public enum FileIndex {
    /// The most files read from one folder: past it a folder is mostly what nobody looks for by name.
    public static let limit = 200_000

    /// A folder's files: what git tracks and the untracked it doesn't ignore, else every file outside `.git`,
    /// `node_modules` and build folders.
    public static func files(in root: String, on host: any ProjectHost) async throws -> [IndexedFile] {
        let command = """
            if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
            git -c core.quotePath=false ls-files -co --exclude-standard --deduplicate 2>/dev/null; \
            else find . -type d \\( -name .git -o -name node_modules -o -name .build -o -name build -o -name .dart_tool \\) -prune \
            -o -type f -print 2>/dev/null | sed 's|^\\./||'; fi | head -n \(limit) | sed 's|^|file:|'
            """
        // The default 100 KB command limit cuts off even moderately sized projects.
        let output = try await host.run(command, in: root, timeout: .seconds(60), limit: 32_000_000).output
        return decodeFiles(output, root: root)
    }

    /// The host can include shell startup diagnostics in the command output.
    static func decodeFiles(_ output: String, root: String) -> [IndexedFile] {
        output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("file:"), line.count > 5 else { return nil }
            return IndexedFile(root: root, path: String(line.dropFirst(5)))
        }
    }

    /// Every folder's files, read at once, in the folders' order.
    public static func files(in roots: [String], on host: any ProjectHost) async -> [IndexedFile] {
        await withTaskGroup(of: (Int, [IndexedFile]).self) { group in
            for (index, root) in roots.enumerated() {
                group.addTask { (index, (try? await files(in: root, on: host)) ?? []) }
            }
            var read = [[IndexedFile]](repeating: [], count: roots.count)
            for await (index, files) in group { read[index] = files }
            return read.flatMap { $0 }
        }
    }

    /// The files matching `query`, best first, at most `count`. Words separated by spaces must each match; a word
    /// matches when its characters appear in order in the path, preferring the file's name, runs of characters
    /// and the starts of words. A word ending in `/` or naming a repository, such as `api/`, keeps to that repository.
    public static func search(_ query: String, in files: [IndexedFile], count: Int = 100) -> [IndexedFile] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        var scored: [(IndexedFile, Int, Int)] = []
        let repositories = Set(files.map { $0.repository.lowercased() })
        for (order, file) in files.enumerated() {
            var total = 0
            var matched = true
            for word in words {
                // A word naming a repository with a slash narrows to it.
                if word.hasSuffix("/"), repositories.contains(String(word.dropLast())) {
                    if file.repository.lowercased() != word.dropLast() { matched = false; break }
                    continue
                }
                guard let score = score(word, in: file) else { matched = false; break }
                total += score
            }
            if matched { scored.append((file, total, order)) }
        }
        // Equal matches: the shorter path, then the project's order of repositories and files.
        scored.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path.count != $1.0.path.count ? $0.0.path.count < $1.0.path.count : $0.2 < $1.2 }
        return scored.prefix(count).map(\.0)
    }

    /// How well `word` (lowercased) matches a file; nil when it doesn't.
    static func score(_ word: String, in file: IndexedFile) -> Int? {
        let name = file.name.lowercased()
        // In the name alone: the best place.
        if let inName = match(word, in: name) {
            var score = 1000 + inName
            if name == word { score += 2000 }
            else if name.hasPrefix(word) || (name as NSString).deletingPathExtension == word { score += 800 }
            else if name.contains(word) { score += 400 }
            return score
        }
        // Across the path, as `ctrl/user` or `srcmain`.
        return match(word, in: file.path.lowercased())
    }

    /// Whether `word`'s characters appear in `text` in order; a run of characters and the start of a word score more.
    static func match(_ word: String, in text: String) -> Int? {
        let pattern = Array(word.unicodeScalars)
        let characters = Array(text.unicodeScalars)
        var index = 0
        var score = 0
        var previous = -2
        for (position, character) in characters.enumerated() where index < pattern.count {
            guard character == pattern[index] else { continue }
            if position == previous + 1 { score += 15 }
            if position == 0 || "/_-. ".unicodeScalars.contains(characters[position - 1]) { score += 10 }
            score += 1
            previous = position
            index += 1
        }
        return index == pattern.count ? score - characters.count / 8 : nil
    }
}
