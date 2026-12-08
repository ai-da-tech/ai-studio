import Foundation
import MCPKit

/// MongoDB's own programs, as the mongo-compass extension runs them: mongosh for a console, mongodump and
/// mongorestore for a database's dump. The connection string never goes on a command line, which anyone on the Mac
/// can read with `ps`: mongosh reads it from its environment, the tools from a configuration file only the user can
/// read, deleted as the tool ends.
public enum MongoCommandLine {
    public enum Tool: String, Sendable { case mongosh, mongodump, mongorestore }

    /// What to start: the program, its arguments and what goes into its environment.
    public struct Launch: Sendable, Equatable {
        public let executable: String
        public let arguments: [String]
        public let environment: [String: String]
    }

    static let uriVariable = "AI_STUDIO_MONGO_URI"
    static let configVariable = "AI_STUDIO_MONGO_CONFIG"

    /// The program on the PATH AI Studio gives its tools (Homebrew's folders among them); nil when not installed.
    public static func find(_ tool: Tool, path: String = MCPConnection.toolPath,
                            isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        (path.split(separator: ":").map(String.init) + DatabaseToolPackage.installedFolders).map { "\($0)/\(tool.rawValue)" }.first(where: isExecutable)
    }

    /// Where to get a missing program.
    public static func installHint(_ tool: Tool) -> String {
        tool == .mongosh ? "brew install mongosh" : "brew install mongodb/brew/mongodb-database-tools"
    }

    /// mongosh connected to `uri`, in `database` when given.
    public static func shell(_ mongosh: String, uri: String, database: String? = nil) -> Launch {
        var script = "db = connect(process.env.\(uriVariable))"
        if let database { script += ".getSiblingDB(\(jsonString(database)))" }
        script += "; undefined"
        return Launch(executable: mongosh, arguments: ["--nodb", "--shell", "--eval", script], environment: [uriVariable: uri])
    }

    /// mongodump of a database, or of one of its collections, into a gzipped archive.
    public static func dump(_ mongodump: String, config: URL, database: String, collection: String? = nil, to archive: URL) -> Launch {
        var arguments = ["--config=" + config.path(percentEncoded: false), "--db=" + database]
        if let collection { arguments.append("--collection=" + collection) }
        arguments += ["--archive=" + archive.path(percentEncoded: false), "--gzip"]
        return wrapped(mongodump, arguments, config: config)
    }

    /// mongorestore of an archive (gzipped when it ends in .gz) or a dump folder. `from`/`to`: the database the dump
    /// holds, restored under another name; `drop`: each collection is dropped before it is restored.
    public static func restore(_ mongorestore: String, config: URL, from dump: URL, isFolder: Bool,
                               database from: String? = nil, as to: String? = nil, drop: Bool = false) -> Launch {
        var arguments = ["--config=" + config.path(percentEncoded: false)]
        if let from {
            arguments.append("--nsInclude=\(from).*")
            if let to, to != from { arguments += ["--nsFrom=\(from).*", "--nsTo=\(to).*"] }
        }
        if drop { arguments.append("--drop") }
        if isFolder {
            arguments.append("--dir=" + dump.path(percentEncoded: false))
        } else {
            arguments.append("--archive=" + dump.path(percentEncoded: false))
            if dump.pathExtension.lowercased() == "gz" { arguments.append("--gzip") }
        }
        return wrapped(mongorestore, arguments, config: config)
    }

    /// The tools' configuration file with the connection string, readable by the user alone.
    public static func writeConfig(uri: String, in folder: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let file = folder.appending(path: "mongo-\(UUID().uuidString).yaml")
        // A JSON string is a YAML double-quoted scalar too.
        let data = Data("uri: \(jsonString(withoutDatabase(uri)))\n".utf8)
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// Runs the tool through a shell that deletes the configuration as it ends — or is stopped — and says how it ended.
    static func wrapped(_ executable: String, _ arguments: [String], config: URL) -> Launch {
        let script = #"trap 'rm -f "$\#(configVariable)"' EXIT HUP INT TERM; "$@"; status=$?; echo; if [ $status -eq 0 ]; then echo "[done]"; else echo "[failed: exit $status]"; fi; exit $status"#
        return Launch(executable: "/bin/sh", arguments: ["-c", script, "sh", executable] + arguments,
                      environment: [configVariable: config.path(percentEncoded: false)])
    }

    /// The connection string without its database, which mongodump and mongorestore refuse beside `--db`: it stays
    /// as `authSource`, the database users sign in to, as the driver reads it when no authSource is given.
    static func withoutDatabase(_ uri: String) -> String {
        guard let scheme = uri.range(of: "://") else { return uri }
        let rest = uri[scheme.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return uri }
        let hosts = uri[..<slash]
        let tail = rest[rest.index(after: slash)...]
        let (database, query) = tail.firstIndex(of: "?").map { (String(tail[..<$0]), String(tail[tail.index(after: $0)...])) } ?? (String(tail), "")
        var options = query.split(separator: "&").map(String.init)
        if !database.isEmpty, !options.contains(where: { $0.lowercased().hasPrefix("authsource=") }) {
            options.append("authSource=" + database)
        }
        return hosts + "/" + (options.isEmpty ? "" : "?" + options.joined(separator: "&"))
    }

    static func jsonString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }
}

extension MongoSession {
    /// Inserts the documents of a JSON file — an array, one document, or JSON Lines as `mongoexport` and the export
    /// here write them, in Extended JSON or as mongosh writes them — `batch` at a time. Returns how many went in.
    public func importDocuments(_ database: String, _ collection: String, from file: URL, batch: Int = 500,
                                progress: @Sendable (Int) -> Void = { _ in }) async throws -> Int {
        let text = try String(contentsOf: file, encoding: .utf8)
        let items = try Self.documents(inFile: text)
        var inserted = 0
        var start = 0
        while start < items.count {
            try Task.checkCancellation()
            let chunk = items[start..<min(start + batch, items.count)]
            inserted += try await insert(database, collection, items: Array(chunk))
            start += batch
            progress(inserted)
        }
        return inserted
    }

    /// The documents of a file: a JSON array, one document, or one document a line.
    static func documents(inFile text: String) throws -> [BSON] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("[") {
            let parsed = try MongoShell.document(trimmed)
            return parsed.array ?? [parsed]
        }
        if let whole = try? MongoShell.document(trimmed), whole.document != nil { return [whole] }
        return try trimmed.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { try MongoShell.document($0) }
    }
}
