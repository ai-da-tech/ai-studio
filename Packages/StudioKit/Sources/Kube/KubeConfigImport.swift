import Foundation
import MCPKit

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
        let work = fileManager.temporaryDirectory.appending(path: "ai-studio-kubeconfig-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: work) }
        let incoming = work.appending(path: "incoming")
        try write(Data(text.utf8), to: incoming)

        let added = try await view(incoming)
        let targetPath = target.path(percentEncoded: false)
        let exists = fileManager.fileExists(atPath: targetPath)
        let existing = exists ? try await view(target) : [:]
        let (renamedFile, renamed) = try renaming(added, apart: existing)
        guard let contexts = renamedFile["contexts"] as? [[String: Any]], !contexts.isEmpty else {
            throw KubeConfig.Failure(message: String(localized: "There are no contexts in it."))
        }
        let prepared = work.appending(path: "prepared")
        // kubectl reads JSON as YAML, which doesn't take an escaped slash.
        try write(try JSONSerialization.data(withJSONObject: renamedFile, options: .withoutEscapingSlashes), to: prepared)

        // The Mac's own file first: its current context and its entries stay as they are.
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        environment["KUBECONFIG"] = ((exists ? [targetPath] : []) + [prepared.path(percentEncoded: false)]).joined(separator: ":")
        let merged = try await KubeConfig.run(["kubectl", "config", "view", "--flatten"], environment: environment)

        let backup = exists ? try Self.backup(target, now: now) : nil
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(merged, to: target)
        return Outcome(added: contexts.compactMap { $0["name"] as? String }, renamed: renamed, backup: backup)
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

    /// A kubeconfig as kubectl reads it, secrets included, as JSON.
    static func view(_ file: URL) async throws -> [String: Any] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        environment["KUBECONFIG"] = file.path(percentEncoded: false)
        let data = try await KubeConfig.run(["kubectl", "config", "view", "--raw", "-o", "json"], environment: environment)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KubeConfig.Failure(message: String(localized: "That isn't a kubeconfig."))
        }
        return object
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
