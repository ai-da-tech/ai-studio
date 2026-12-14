import Foundation

/// Clusters added to the Mac's kubeconfig from another one — a file, or text from the clipboard — as kubectl's own
/// documentation merges them (`kubectl config view --flatten` over both). Names the kubeconfig has already are
/// renamed in what is added (`dev` becomes `dev-2`), since kubectl keeps the first of two alike and a new context
/// would quietly take an old user's credentials. The old file is kept beside it first.
public enum KubeConfigImport {
    public struct Outcome: Sendable, Equatable {
        /// The contexts added, under the names they have now.
        public let added: [String]
        /// Contexts renamed on the way in: the name in the added file → the name given.
        public let renamed: [String: String]
        /// Where the kubeconfig was copied before it was written.
        public let backup: URL?
    }

    public static var defaultTarget: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".kube/config")
    }

    /// Adds the contexts of `text`, a kubeconfig in YAML or JSON, to `target`.
    public static func merge(_ text: String, into target: URL = defaultTarget, now: Date = .now) async throws -> Outcome {
        let fileManager = FileManager.default
        let added = try KubeConfigFile.parse(text)
        let targetPath = target.path(percentEncoded: false)
        let exists = fileManager.fileExists(atPath: targetPath)
        let existing = exists ? try await view(target) : [:]
        let (renamedFile, renamed) = try renaming(added, apart: existing)
        guard let contexts = renamedFile["contexts"] as? [[String: Any]], !contexts.isEmpty else {
            throw KubeConfig.Failure(message: String(localized: "There are no contexts in it."))
        }
        // The Mac's own file first: its current context and its entries stay as they are.
        let merged = KubeConfigFile.flattened(KubeConfigFile.merge(exists ? [existing, renamedFile] : [renamedFile]))

        let backup = exists ? try Self.backup(target, now: now) : nil
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(Data(KubeConfigFile.yaml(merged).utf8), to: target)
        return Outcome(added: contexts.compactMap { $0["name"] as? String }, renamed: renamed, backup: backup)
    }

    /// Takes `contexts` out of `target`, with the clusters and users no context left uses; the old file is kept
    /// beside it first. Returns the contexts that were there and went.
    @discardableResult
    public static func remove(contexts: [String], from target: URL = defaultTarget, now: Date = .now) async throws -> [String] {
        guard FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) else { return [] }
        let (file, removed) = removing(contexts, from: try await view(target))
        guard !removed.isEmpty else { return [] }
        _ = try backup(target, now: now)
        try write(Data(KubeConfigFile.yaml(file).utf8), to: target)
        return removed
    }

    static func removing(_ contexts: [String], from file: [String: Any]) -> ([String: Any], [String]) {
        var file = file
        let all = file["contexts"] as? [[String: Any]] ?? []
        let removed = all.compactMap { $0["name"] as? String }.filter(contexts.contains)
        let kept = all.filter { !contexts.contains($0["name"] as? String ?? "") }
        file["contexts"] = kept
        func used(_ key: String) -> Set<String> {
            Set(kept.compactMap { ($0["context"] as? [String: Any])?[key] as? String })
        }
        let clusters = used("cluster"), users = used("user")
        let gone = all.filter { contexts.contains($0["name"] as? String ?? "") }
        let goneClusters = Set(gone.compactMap { ($0["context"] as? [String: Any])?["cluster"] as? String }).subtracting(clusters)
        let goneUsers = Set(gone.compactMap { ($0["context"] as? [String: Any])?["user"] as? String }).subtracting(users)
        file["clusters"] = (file["clusters"] as? [[String: Any]] ?? []).filter { !goneClusters.contains($0["name"] as? String ?? "") }
        file["users"] = (file["users"] as? [[String: Any]] ?? []).filter { !goneUsers.contains($0["name"] as? String ?? "") }
        if let current = file["current-context"] as? String, contexts.contains(current) {
            file["current-context"] = kept.first?["name"] as? String ?? ""
        }
        return (file, removed)
    }

    /// Copies the kubeconfig beside itself (`config.backup-2026-12-09 120000`), readable by the user alone.
    static func backup(_ target: URL, now: Date) throws -> URL {
        let fileManager = FileManager.default
        let stamp = now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).dateTimeSeparator(.standard).timeSeparator(.omitted))
        let copy = target.deletingLastPathComponent().appending(path: "\(target.lastPathComponent).backup-\(stamp)")
        try? fileManager.removeItem(at: copy)
        try fileManager.copyItem(at: target, to: copy)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path(percentEncoded: false))
        return copy
    }

    /// A kubeconfig as kubectl reads it, secrets included, its relative paths made absolute.
    static func view(_ file: URL) async throws -> [String: Any] {
        let path = file.path(percentEncoded: false)
        return try KubeConfigFile.load([path])
    }

    /// The added kubeconfig with its clusters, users and contexts renamed where `existing` has the name already,
    /// its contexts pointed at the new names; and the contexts renamed.
    static func renaming(_ added: [String: Any], apart existing: [String: Any]) throws -> ([String: Any], [String: String]) {
        func names(_ file: [String: Any], _ key: String) -> Set<String> {
            Set((file[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        }
        var file = added
        var maps: [String: [String: String]] = [:]
        for key in ["clusters", "users", "contexts"] {
            var taken = names(existing, key).union(names(added, key))
            var map: [String: String] = [:]
            var entries = file[key] as? [[String: Any]] ?? []
            for index in entries.indices {
                guard let name = entries[index]["name"] as? String, names(existing, key).contains(name) else { continue }
                var number = 2
                while taken.contains("\(name)-\(number)") { number += 1 }
                let fresh = "\(name)-\(number)"
                taken.insert(fresh)
                map[name] = fresh
                entries[index]["name"] = fresh
            }
            if key == "contexts" {
                for index in entries.indices {
                    guard var context = entries[index]["context"] as? [String: Any] else { continue }
                    if let cluster = context["cluster"] as? String, let fresh = maps["clusters"]?[cluster] { context["cluster"] = fresh }
                    if let user = context["user"] as? String, let fresh = maps["users"]?[user] { context["user"] = fresh }
                    entries[index]["context"] = context
                }
                if let current = file["current-context"] as? String, let fresh = map[current] { file["current-context"] = fresh }
            }
            maps[key] = map
            file[key] = entries
        }
        return (file, maps["contexts"] ?? [:])
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
    }
}
