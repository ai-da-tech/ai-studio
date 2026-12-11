import Foundation

/// `.vscode/launch.json`, for writing one configuration into it: the others, compounds and settings stay,
/// comments don't, since the file is written again as plain JSON.
public enum LaunchFile {
    static func root(_ text: String?) throws -> [String: Any] {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ["version": "0.2.0", "configurations": [[String: Any]]()] }
        guard let data = JSONC.plain(text).data(using: .utf8), let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ContainerRunError("launch.json isn't a JSON object.")
        }
        return root
    }

    static func configurations(_ text: String) -> [[String: Any]] {
        ((try? root(text))?["configurations"] as? [[String: Any]]) ?? []
    }

    /// The file with `configuration` in place of those named `replacing` (or of its own name), where the first
    /// of them was or at the end; with nil, only those taken out.
    public static func saved(_ configuration: [String: Any]?, replacing names: [String], into text: String?) throws -> String {
        var root = try root(text)
        var list = root["configurations"] as? [[String: Any]] ?? []
        let gone = Set(names + [configuration?["name"] as? String].compactMap(\.self))
        let at = list.firstIndex { gone.contains($0["name"] as? String ?? "") } ?? list.count
        let before = list[..<at].filter { !gone.contains($0["name"] as? String ?? "") }
        let after = list[at...].filter { !gone.contains($0["name"] as? String ?? "") }
        list = Array(before) + [configuration].compactMap(\.self) + Array(after)
        root["configurations"] = list
        if root["version"] == nil { root["version"] = "0.2.0" }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}
