import Foundation

/// A line of a file with the commit that last changed it, as `git blame` tells it.
public struct BlameLine: Sendable, Equatable, Identifiable {
    public let number: Int
    public let hash: String
    public let author: String
    public let date: Date
    public let summary: String
    /// The file's path in that commit, which differs from today's before a rename.
    public let path: String
    public let text: String
    public var id: Int { number }
    public var short: String { String(hash.prefix(8)) }
    /// Lines not committed yet.
    public var isUncommitted: Bool { hash.allSatisfy { $0 == "0" } }

    /// The commit as the file's history lists it, for its diff.
    public var commit: GitHistory.Commit {
        GitHistory.Commit(hash: hash, short: short, author: author, date: date, subject: summary, path: path)
    }
}

extension GitRepository {
    /// Each line of the file (relative to the repository) with the commit that last changed it, following moves
    /// within the file and copies from others in the same commit; the working copy's own changes as uncommitted.
    public func blame(_ path: String) async throws -> [BlameLine] {
        Self.parseBlame(try await gitLarge("blame --line-porcelain -M -- \(Shell.quote(path))", timeout: .seconds(300)))
    }

    /// `--line-porcelain`: for every line a header (`hash original final [count]`), the commit's fields, then the
    /// line itself after a tab.
    static func parseBlame(_ output: String) -> [BlameLine] {
        var lines: [BlameLine] = []
        var hash = "", number = 0, author = "", date = Date.distantPast, summary = "", path = ""
        var expectsHeader = true
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("\t") {
                lines.append(BlameLine(number: number, hash: hash, author: author, date: date, summary: summary,
                                       path: path, text: String(line.dropFirst())))
                expectsHeader = true
                continue
            }
            if expectsHeader {
                let fields = line.split(separator: " ")
                guard fields.count >= 3, fields[0].count >= 40 else { continue }
                hash = String(fields[0])
                number = Int(fields[2]) ?? number + 1
                expectsHeader = false
                continue
            }
            guard let space = line.firstIndex(of: " ") else { continue }
            let key = line[..<space], value = String(line[line.index(after: space)...])
            switch key {
            case "author": author = value
            case "author-time": date = Date(timeIntervalSince1970: TimeInterval(value) ?? 0)
            case "summary": summary = value
            case "filename": path = value
            default: break
            }
        }
        return lines
    }
}
