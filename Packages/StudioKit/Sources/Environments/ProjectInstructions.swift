import BuiltinTools
import Foundation

/// The instructions a project's repositories keep for agents: each repository's `AGENTS.md`, or its
/// `CLAUDE.md` when it has no `AGENTS.md`, read where the project is.
public enum ProjectInstructions {
    public static let fileNames = ["AGENTS.md", "CLAUDE.md"]
    /// The most of each file an agent gets, so a huge one doesn't crowd out the conversation.
    public static let limit = 32_000

    /// The instructions of the repositories in `folders`, the main one first, ready for an agent's system prompt;
    /// nil when none has any.
    public static func load(from host: any ProjectHost, folders: [String]) async -> String? {
        var sections: [String] = []
        for folder in folders {
            guard let (name, text) = await read(folder, from: host) else { continue }
            let path = ((folder as NSString).lastPathComponent as NSString).appendingPathComponent(name)
            sections.append("## \(path)\n\n" + truncated(text, limit: limit))
        }
        guard !sections.isEmpty else { return nil }
        return "The project's repositories give these instructions for agents; follow them:\n\n" + sections.joined(separator: "\n\n")
    }

    private static func read(_ folder: String, from host: any ProjectHost) async -> (String, String)? {
        for name in fileNames {
            guard let data = try? await host.read((folder as NSString).appendingPathComponent(name)) else { continue }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return (name, text) }
        }
        return nil
    }
}
