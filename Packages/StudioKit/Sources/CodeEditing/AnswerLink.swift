import Foundation

public enum AnswerLink: Equatable, Sendable {
    case document(URL)
    case external
    case unavailable
    case relative(String)

    public static func linkingPaths(_ input: AttributedString) -> AttributedString {
        var result = input
        let text = String(input.characters)
        if text.contains(".") {
            // A quoted path or a path on a line of its own can contain spaces.
            for match in text.matches(of: /(?:^|["«\x27])((?:\.\/|~\/|\/|[\w.-]+\/)[^<>"«»\x27\n:]+\.\w+(?::\d+(?::\d+)?)?)(?=$|["»\x27])|["«\x27]([\w.+ -]+\.\w+)["»\x27]/) {
                guard let path = match.1 ?? match.2 else { continue }
                guard path.contains(" "), !path.contains(" ./"), !path.contains(" /"),
                      let start = AttributedString.Index(path.startIndex, within: result),
                      let end = AttributedString.Index(path.endIndex, within: result),
                      result[start..<end].runs.allSatisfy({ $0.link == nil }) else { continue }
                result[start..<end].link = URL(string: "studio-file:" + path)
            }
            for run in input.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) == true {
                let path = String(input[run.range].characters)
                if path.wholeMatch(of: /(?:(?:\.\/|~\/|\/|[\w.-]+\/)[^<>"\n:]+|[\w.+ -]+)\.\w+(?::\d+(?::\d+)?)?/) != nil {
                    result[run.range].link = URL(string: "studio-file:" + path)
                }
            }
            for match in text.matches(of: /(?:(?:\.\/|~\/|\/|[\w.-]+\/)[^\s<>"\x27\]\[():]+\.\w+(?::\d+(?::\d+)?)?|[\w.-]+\.\w+:\d+(?::\d+)?|[\w.+-]+\.(?i:dmg|pkg|zip|apk|swift|md|json|txt|csv|pdf|py|ts|js))(?=$|[\s.,;!?)}\]"»\x27])/) {
                if match.range.lowerBound != text.startIndex {
                    let previous = text[text.index(before: match.range.lowerBound)]
                    if !previous.isWhitespace && !"([\"'«".contains(previous) { continue }
                }
                guard let start = AttributedString.Index(match.range.lowerBound, within: result),
                      let end = AttributedString.Index(match.range.upperBound, within: result),
                      result[start..<end].runs.allSatisfy({ $0.link == nil }) else { continue }
                result[start..<end].link = URL(string: "studio-file:" + String(match.output))
            }
        }
        for run in result.runs {
            if let url = run.link, url.absoluteString.wholeMatch(of: /[\w.-]+\.\w+:\d+(?::\d+)?/) != nil {
                result[run.range].link = URL(string: "studio-file:" + url.absoluteString)
                continue
            }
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

    public static func line(_ link: URL) -> Int? {
        if let fragment = link.fragment, let match = fragment.wholeMatch(of: /L(\d+)/) { return Int(match.1) }
        return link.path(percentEncoded: false).firstMatch(of: /:(\d+)(?::\d+)?$/).flatMap { Int($0.1) }
    }

    public init(_ link: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let scheme = link.scheme?.lowercased()
        guard scheme == nil || scheme == "file" || scheme == "sandbox" || scheme == "studio-file" else { self = .external; return }
        guard link.host == nil || link.host == "" || link.host?.lowercased() == "localhost",
              link.user == nil, link.port == nil else { self = .unavailable; return }
        let raw = link.path(percentEncoded: false)
        let path = link.isFileURL ? raw : raw.replacing(/:\d+(?::\d+)?$/, with: "")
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
