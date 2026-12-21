import Foundation

public enum AnswerLink: Equatable, Sendable {
    case document(URL)
    case external
    case unavailable
    case relative(String)

    public static func linkingPaths(_ input: AttributedString) -> AttributedString {
        var result = input
        let text = String(input.characters)
        if text.contains("./") {
            for match in text.matches(of: /\.\/[^\s<>"\x27\]\[()]+\.[\w]+(?=$|[\s.,;:!?)}\]])/) {
                if match.range.lowerBound != text.startIndex {
                    let previous = text[text.index(before: match.range.lowerBound)]
                    if previous.isLetter || previous.isNumber || "_./:".contains(previous) { continue }
                }
                guard let start = AttributedString.Index(match.range.lowerBound, within: result),
                      let end = AttributedString.Index(match.range.upperBound, within: result),
                      result[start..<end].runs.allSatisfy({ $0.link == nil }) else { continue }
                result[start..<end].link = URL(string: String(match.output))
            }
        }
        for run in result.runs {
            guard let url = run.link, url.scheme == nil, case .relative = AnswerLink(url) else { continue }
            result[run.range].link = URL(string: "studio-file:" + url.absoluteString)
        }
        return result
    }

    public static func matches(_ path: String, roots: [URL]) -> [URL] {
        var files: [URL] = []
        for root in roots where root.isFileURL {
            let base = root.standardizedFileURL.resolvingSymlinksInPath()
            let candidate = base.appending(path: path).standardizedFileURL
            let target = candidate.resolvingSymlinksInPath()
            guard target.pathComponents.starts(with: base.pathComponents),
                  target.pathComponents.count > base.pathComponents.count,
                  FileManager.default.fileExists(atPath: target.path), !files.contains(target) else { continue }
            files.append(target)
        }
        return files
    }

    public init(_ link: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let scheme = link.scheme?.lowercased()
        guard scheme == nil || scheme == "file" || scheme == "sandbox" || scheme == "studio-file" else { self = .external; return }
        guard link.host == nil || link.host == "" || link.host?.lowercased() == "localhost",
              link.user == nil, link.port == nil else { self = .unavailable; return }
        let path = link.path(percentEncoded: false)
        guard !path.contains("\0"), !path.hasPrefix("//") else { self = .unavailable; return }
        if (scheme == nil || scheme == "studio-file"), !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") {
            self = .relative(path)
        } else if path.hasPrefix("~/") {
            self = .document(home.appending(path: String(path.dropFirst(2))).standardizedFileURL)
        } else if path.hasPrefix("/") {
            self = .document(URL(filePath: path).standardizedFileURL)
        } else {
            self = .unavailable
        }
    }
}
