import Foundation

/// An object as YAML, as `kubectl edit` shows it, and the edit put back: the API server reads and writes YAML itself,
/// so nothing here parses it. The edit is first sent with `dryRun=All` — the server checks it, defaults it and keeps
/// nothing — and what it would become is shown against what is; only then is it sent for real. The object's
/// resourceVersion goes with it, so an edit made over someone else's change is refused rather than undoing it.
public enum KubeYAML {
    /// The YAML without `metadata.managedFields`, which is the server's bookkeeping, long, and refused in an edit.
    public static func withoutManagedFields(_ text: String) -> String {
        var lines: [Substring] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if skipping {
                // The list goes on while its lines are indented past `metadata`'s keys or are its items.
                if line.hasPrefix("   ") || line.hasPrefix("  - ") || line.hasPrefix("  -\t") { continue }
                skipping = false
            }
            if line == "  managedFields:" {
                skipping = true
                continue
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// A Secret's YAML with its values as dots: the keys of its top-level `data` and `stringData` stay.
    public static func maskingSecretValues(_ text: String) -> String {
        var inData = false
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if !line.hasPrefix(" "), !line.isEmpty {
                inData = line == "data:" || line == "stringData:"
                return String(line)
            }
            guard inData, line.hasPrefix("  "), !line.hasPrefix("   "), let colon = line.range(of: ": ") else { return String(line) }
            return String(line[..<colon.upperBound]) + "•••"
        }.joined(separator: "\n")
    }

    /// One line of a diff between two texts.
    public struct Line: Sendable, Hashable {
        public enum Kind: Sendable { case same, added, removed, gap }
        public let kind: Kind
        public let text: String
        public let old: Int?
        public let new: Int?
    }

    /// The lines that differ between `old` and `new`, with `context` lines around each change and a gap line for
    /// what's left out; empty when they're the same.
    public static func diff(_ old: String, _ new: String, context: Int = 3) -> [Line] {
        // A text's last line break ends its last line, not a line of its own; an empty text has no lines.
        let split = { (text: String) in
            (text.hasSuffix("\n") ? String(text.dropLast()) : text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        let before = old.isEmpty ? [] : split(old)
        let after = new.isEmpty ? [] : split(new)
        let difference = after.difference(from: before)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        guard !removed.isEmpty || !inserted.isEmpty else { return [] }
        // Every line in order: the old ones removed before the new ones added in their place.
        var all: [Line] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) {
                all.append(Line(kind: .removed, text: before[i], old: i + 1, new: nil))
                i += 1
            } else if j < after.count, inserted.contains(j) {
                all.append(Line(kind: .added, text: after[j], old: nil, new: j + 1))
                j += 1
            } else {
                if i < before.count, j < after.count { all.append(Line(kind: .same, text: after[j], old: i + 1, new: j + 1)) }
                i += 1
                j += 1
            }
        }
        let changed = all.indices.filter { all[$0].kind != .same }
        var shown = Set<Int>()
        for index in changed {
            for near in max(0, index - context)...min(all.count - 1, index + context) { shown.insert(near) }
        }
        var lines: [Line] = []
        var last = -1
        for index in shown.sorted() {
            if index > last + 1 { lines.append(Line(kind: .gap, text: "", old: nil, new: nil)) }
            lines.append(all[index])
            last = index
        }
        if last < all.count - 1 { lines.append(Line(kind: .gap, text: "", old: nil, new: nil)) }
        return lines
    }
}

extension KubeClient {
    /// The object as YAML, without its managed fields.
    public func yaml(_ kind: KubeKind, name: String, namespace: String?) async throws -> String {
        let data = try await fetch(kind.path(of: name, namespace: namespace), query: [:], accept: "application/yaml")
        return KubeYAML.withoutManagedFields(String(decoding: data, as: UTF8.self))
    }

    /// Puts the edited YAML in the object's place, as `kubectl replace` does; with `dryRun` the server only checks it.
    /// What the object is (or would be) after, as YAML without managed fields.
    public func replace(_ kind: KubeKind, name: String, namespace: String?, yaml: String, dryRun: Bool) async throws -> String {
        let data = try await change("PUT", kind.path(of: name, namespace: namespace), query: dryRun ? ["dryRun": "All"] : [:],
                                    body: Data(yaml.utf8), type: "application/yaml", accept: "application/yaml")
        return KubeYAML.withoutManagedFields(String(decoding: data, as: UTF8.self))
    }

    /// Deletes any object, as `kubectl delete` does: what it owns goes after it, in the background.
    public func delete(_ kind: KubeKind, name: String, namespace: String?, dryRun: Bool = false) async throws {
        var query = ["propagationPolicy": "Background"]
        if dryRun { query["dryRun"] = "All" }
        _ = try await change("DELETE", kind.path(of: name, namespace: namespace), query: query, body: Data(), type: "application/json")
    }
}
