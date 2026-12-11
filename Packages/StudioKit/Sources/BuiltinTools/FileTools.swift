import AgentKit
import Foundation

/// Reads a text file, numbered by line, a slice at a time.
public struct ReadFileTool: Tool {
    /// The most a read returns, in bytes — some 13,000 tokens.
    static let readLimit = 40_000

    public let spec = ToolSpec(
        name: "read_file",
        description: "Read a text file on this Mac. Lines come numbered. For long files, read a slice with offset and limit.",
        inputSchema: schema([
            ("path", "string", "Absolute path, or relative to the home folder; ~ works."),
            ("offset", "integer", "First line to read, from 1. Default 1."),
            ("limit", "integer", "How many lines to read. Default 2000.")
        ], required: ["path"]),
        risk: .read
    )

    public init() {}

    public func spec(for arguments: JSONValue) -> ToolSpec {
        guard let path = arguments["path"]?.stringValue, isPrivatePath(resolvePath(path)) else { return spec }
        return spec.with(risk: .external, note: "This file may hold secrets, so the user is asked.")
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let url = resolvePath(try arguments.string("path"))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return ToolResult("No such file: \(url.path)", isError: true)
        }
        if isDirectory.boolValue {
            return ToolResult("\(url.path) is a folder; use list_files.", isError: true)
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let text = String(data: data, encoding: .utf8) else {
            return ToolResult("\(url.path) is not UTF-8 text (\(data.count) bytes).", isError: true)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let offset = max(1, arguments.optionalInt("offset") ?? 1)
        let limit = min(max(1, arguments.optionalInt("limit") ?? 2000), 100_000)
        guard offset <= lines.count else {
            return ToolResult("The file has \(lines.count) lines; offset \(offset) is past the end.", isError: true)
        }
        // Whole lines up to the line limit or `readLimit` bytes, whichever comes first: a result stays in the
        // conversation and is sent again with every later step, so a long file is read in slices.
        var shown: [String] = []
        var size = 0
        for (index, line) in lines[(offset - 1)..<min(lines.count, offset - 1 + limit)].enumerated() {
            let numbered = "\(offset + index)\t\(line)"
            if !shown.isEmpty, size + numbered.utf8.count > Self.readLimit { break }
            shown.append(numbered)
            size += numbered.utf8.count + 1
        }
        var numbered = shown.joined(separator: "\n")
        if offset - 1 + shown.count < lines.count {
            numbered += "\n… [\(lines.count - (offset - 1 + shown.count)) more lines; read on with offset \(offset + shown.count)]"
        }
        return ToolResult(truncated(numbered))
    }
}

/// Lists a folder: folders end in `/`.
public struct ListFilesTool: Tool {
    public let spec = ToolSpec(
        name: "list_files",
        description: "List the files and folders in a folder on this Mac. Folders end in /.",
        inputSchema: schema([
            ("path", "string", "Absolute path, or relative to the home folder; ~ works. Default: the home folder."),
            ("include_hidden", "boolean", "Also list names starting with a dot.")
        ], required: []),
        risk: .read
    )

    public init() {}

    public func spec(for arguments: JSONValue) -> ToolSpec {
        guard let path = arguments["path"]?.stringValue, isPrivatePath(resolvePath(path)) else { return spec }
        return spec.with(risk: .external, note: "This folder may hold secrets, so the user is asked.")
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let url = resolvePath(arguments.optionalString("path") ?? "~")
        let hidden = arguments["include_hidden"] == .bool(true)
        let entries = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: hidden ? [] : [.skipsHiddenFiles]
        )
        let names: [String] = entries.map { (entry: URL) -> String in
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return entry.lastPathComponent + (isDirectory ? "/" : "")
        }.sorted { (first: String, second: String) in first.localizedStandardCompare(second) == .orderedAscending }
        let shown = names.prefix(500).joined(separator: "\n")
        let more = names.count > 500 ? "\n… [\(names.count - 500) more]" : ""
        return ToolResult(names.isEmpty ? "(empty)" : shown + more)
    }
}

/// Finds files with Spotlight, by name or by what is inside them.
public struct SpotlightSearchTool: Tool {
    public let spec = ToolSpec(
        name: "spotlight_search",
        description: "Find files on this Mac with Spotlight, by words in their name or content. Returns paths, best matches first.",
        inputSchema: schema([
            ("query", "string", "Words to look for, or a Spotlight query such as kMDItemDisplayName == '*.pdf'."),
            ("folder", "string", "Only search inside this folder."),
            ("names_only", "boolean", "Match file names only, not content.")
        ], required: ["query"]),
        risk: .read
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        var mdfind: [String] = []
        if let folder = arguments.optionalString("folder") { mdfind += ["-onlyin", resolvePath(folder).path] }
        if arguments["names_only"] == .bool(true) { mdfind.append("-name") }
        mdfind.append(try arguments.string("query"))
        let result = try await ProcessRunner.run("/usr/bin/mdfind", mdfind, timeout: .seconds(30))
        let paths = result.output.split(separator: "\n")
        guard result.status == 0 else { return ToolResult(result.output, isError: true) }
        let shown = paths.prefix(50).joined(separator: "\n")
        let more = paths.count > 50 ? "\n… [\(paths.count - 50) more; narrow the query or the folder]" : ""
        return ToolResult(paths.isEmpty ? "Nothing found." : shown + more)
    }
}
