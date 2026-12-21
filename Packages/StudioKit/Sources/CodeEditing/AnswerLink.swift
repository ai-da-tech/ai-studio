import Foundation

public enum AnswerLink: Equatable, Sendable {
    case document(URL)
    case external
    case unavailable

    public init(_ link: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let scheme = link.scheme?.lowercased()
        guard scheme == nil || scheme == "file" || scheme == "sandbox" else { self = .external; return }
        guard link.host == nil || link.host == "" || link.host?.lowercased() == "localhost",
              link.user == nil, link.port == nil else { self = .unavailable; return }
        let path = link.path(percentEncoded: false)
        guard !path.contains("\0"), !path.hasPrefix("//") else { self = .unavailable; return }
        if path.hasPrefix("~/") {
            self = .document(home.appending(path: String(path.dropFirst(2))).standardizedFileURL)
        } else if path.hasPrefix("/") {
            self = .document(URL(filePath: path).standardizedFileURL)
        } else {
            self = .unavailable
        }
    }
}
