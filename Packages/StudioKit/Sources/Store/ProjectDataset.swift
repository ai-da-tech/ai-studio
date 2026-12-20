import Foundation
import GRDB

public struct ProjectDataset: Sendable, Identifiable {
    public let id = UUID()
    public let files: [String]
    public static let names = ["train.jsonl", "valid.jsonl", "test.jsonl"]

    public enum Failure: Error { case insufficientGroups }

    /// Read a bounded snapshot for review. Training consumes the reviewed strings, not subsequent disk edits.
    public static func open(in folder: URL) throws -> Self {
        let splits = try names.map { name -> String in
            let url = folder.appending(path: name)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let limit = 32 * 1024 * 1024
            guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            try AnswerDataset.validate(text)
            return text
        }
        try AnswerDataset.validate(splits.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n"))
        return Self(files: splits)
    }

    /// Publish all three files together. Never replace an existing dataset.
    public func save(in parent: URL) throws -> URL {
        let folder = parent.appending(path: "dataset-\(id.uuidString)")
        let staging = parent.appending(path: ".partial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        for (name, content) in zip(Self.names, files) {
            try content.write(to: staging.appending(path: name), atomically: true, encoding: .utf8)
        }
        try FileManager.default.moveItem(at: staging, to: folder)
        return folder
    }
}

extension TaskStore {
    /// One consistent snapshot, including ratings and parent links.
    public func projectDataset(_ project: UUID) throws -> ProjectDataset {
        let (entries, parents) = try writer.read { db in
            let entries = try TaskEntry.fetchAll(db, sql: """
                SELECT e.* FROM taskEntry e JOIN task t ON t.id = e.taskID
                JOIN answerFeedback f ON f.entryID = e.id
                WHERE t.projectID = ? AND f.outcome = 'accepted' ORDER BY e.at, e.id
                """, arguments: [project])
            var parents: [UUID: UUID] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, parentID FROM task WHERE projectID = ? AND parentID IS NOT NULL", arguments: [project]) {
                let key: UUID = row["id"]
                parents[key] = row["parentID"]
            }
            return (entries, parents)
        }
        var groups: [UUID: [String]] = [:]
        for entry in entries {
            let line = try AnswerDataset.export([entry], ratings: [entry.id: .accepted])
            guard !line.isEmpty else { continue }
            var root = entry.taskID
            var seen = Set<UUID>()
            while let next = parents[root], seen.insert(root).inserted { root = next }
            groups[root, default: []].append(line)
        }
        guard groups.count >= 3 else { throw ProjectDataset.Failure.insufficientGroups }
        var files = [String](repeating: "", count: 3)
        let holdout = max(1, groups.count / 10)
        for (index, key) in groups.keys.sorted().enumerated() {
            let target = index < holdout ? 2 : index < holdout * 2 ? 1 : 0
            files[target] += groups[key]!.joined(separator: "\n") + "\n"
        }
        try AnswerDataset.validate(files.joined())
        return ProjectDataset(files: files)
    }
}
