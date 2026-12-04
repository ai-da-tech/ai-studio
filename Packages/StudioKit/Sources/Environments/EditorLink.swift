import Foundation
import Store

/// Links that open a project's file in ai-editor (Gram, a Zed fork) at a line: `gram://file/<path>:<line>` on
/// this Mac, `gram://ssh/<user@host:port>/<path>:<line>` on an SSH host, where the editor connects itself.
/// A sandbox's files are out of its reach.
public enum EditorLink {
    public static let scheme = "gram"

    public static func url(path: String, line: Int? = nil, environment: ProjectEnvironment) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let location = encoded(path) + (line.map { ":\($0)" } ?? "")
        switch environment {
        case .local:
            return URL(string: "\(scheme)://file\(location)")
        case .ssh(let host, let login):
            var authority = ""
            if let user = login?.user, !user.isEmpty { authority += encoded(user, allowed: .urlUserAllowed) + "@" }
            authority += host
            if let port = login?.port { authority += ":\(port)" }
            return URL(string: "\(scheme)://ssh/\(authority)\(location)")
        case .sandbox, .container:
            return nil
        }
    }

    private static func encoded(_ text: String, allowed: CharacterSet = .urlPathAllowed) -> String {
        text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
