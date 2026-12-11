import AgentKit
import BuiltinTools
import Foundation

/// The agent's file and shell tools on a project's host, under the names the built-in ones have, so an agent
/// works the same on this Mac, over SSH and in a sandbox. Relative paths start at the main repository.
public struct HostTools: Sendable {
    public enum Place: Sendable {
        case local, ssh, sandbox
    }

    let host: any ProjectHost
    let place: Place
    /// The repositories' folders on the host; the first is where relative paths start.
    let folders: [String]

    public init(host: any ProjectHost, place: Place, folders: [String]) {
        self.host = host
        self.place = place
        self.folders = folders
    }

    public static let names: Set<String> = ["read_file", "list_files", "write_file", "edit_file", "shell"]

    public var all: [any AgentKit.Tool] {
        [ReadFile(tools: self), ListFiles(tools: self), WriteFile(tools: self), EditFile(tools: self), RunShell(tools: self)]
    }

    var root: String { folders.first ?? "/" }

    /// A path as the host sees it: absolute as given, otherwise under the main repository; `~` stays for the shell.
    func resolve(_ path: String) -> String {
        let path = path.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("/") { return path }
        if path.hasPrefix("~"), place == .local { return (path as NSString).expandingTildeInPath }
        return path.isEmpty || path == "." ? root : (root as NSString).appendingPathComponent(path)
    }

    /// Whether reading `path` asks first: past the project's folders on this Mac or an SSH host — where the user's
    /// keys and other projects are — or a private path inside them. A sandbox holds only the project, so it doesn't.
    func readsPrivately(_ path: String) -> Bool {
        guard place != .sandbox else { return false }
        let resolved = resolve(path)
        guard !resolved.hasPrefix("~") else { return true }
        var standard = (resolved as NSString).standardizingPath
        if place == .local {
            standard = URL(filePath: standard).resolvingSymlinksInPath().path(percentEncoded: false)
            if isPrivatePath(URL(filePath: standard)) { return true }
        }
        let inside = folders.contains { folder in
            var folder = (folder as NSString).standardizingPath
            if place == .local { folder = URL(filePath: folder).resolvingSymlinksInPath().path(percentEncoded: false) }
            return standard == folder || standard.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
        return !inside
    }

    var whereText: String {
        switch place {
        case .local: "on this Mac"
        case .ssh: "on the project's SSH host"
        case .sandbox: "in the project's sandbox"
        }
    }
}

private func schema(_ properties: [(String, String, String)], required: [String]) -> JSONValue {
    var fields: [String: JSONValue] = [:]
    for (name, type, description) in properties {
        fields[name] = .object(["type": .string(type), "description": .string(description)])
    }
    return .object(["type": .string("object"), "properties": .object(fields), "required": .array(required.map { .string($0) })])
}

private func string(_ arguments: JSONValue, _ key: String) throws -> String {
    guard let value = arguments[key]?.stringValue else { throw HostFailure("Missing argument: \(key).") }
    return value
}

private struct ReadFile: AgentKit.Tool {
    let tools: HostTools
    var spec: ToolSpec {
        ToolSpec(
            name: "read_file",
            description: "Read a text file \(tools.whereText). Lines come numbered. For long files, read a slice with offset and limit. Relative paths start at \(tools.root).",
            inputSchema: schema([("path", "string", "The file."), ("offset", "integer", "First line, from 1."), ("limit", "integer", "How many lines.")], required: ["path"]),
            risk: .read
        )
    }

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard tools.readsPrivately(arguments["path"]?.stringValue ?? ".") else { return spec }
        return spec.with(risk: .external, note: "It is outside the project's folders or may hold secrets, so the user is asked.")
    }

    static let lineLimit = 2_000
    static let pageLimit = 40_000

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let path = tools.resolve(try string(arguments, "path"))
        let text = String(decoding: try await tools.host.read(path), as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        // Held to sane values: a negative limit would make an upside-down range, which stops the app.
        let start = min(max((arguments["offset"]?.intValue ?? 1) - 1, 0), Int(Int32.max))
        let count = min(max(arguments["limit"]?.intValue ?? 2000, 1), 100_000)
        guard start < max(lines.count, 1) else { return ToolResult("The file has \(lines.count) lines.") }
        // What is read goes with every later step of the conversation: a minified line is cut, and a page stops at
        // about 40 KB, some 13,000 tokens, with where to read on.
        var result = ""
        var bytes = 0
        var next = start
        while next < min(start + count, lines.count) {
            var line = lines[next]
            if line.count > Self.lineLimit { line = line.prefix(Self.lineLimit) + "… [\(line.count - Self.lineLimit) more characters]" }
            let numbered = "\(next + 1)\t\(line)"
            if bytes > 0, bytes + numbered.utf8.count > Self.pageLimit { break }
            result += (bytes > 0 ? "\n" : "") + numbered
            bytes += numbered.utf8.count + 1
            next += 1
        }
        if next < lines.count { result += "\n[\(lines.count - next) more lines; read on with offset \(next + 1)]" }
        return ToolResult(result)
    }
}

private struct ListFiles: AgentKit.Tool {
    let tools: HostTools
    var spec: ToolSpec {
        ToolSpec(
            name: "list_files",
            description: "List the files and folders in a folder \(tools.whereText). Folders end in /. Relative paths start at \(tools.root).",
            inputSchema: schema([("path", "string", "The folder; leave out for the main repository.")], required: []),
            risk: .read
        )
    }

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard tools.readsPrivately(arguments["path"]?.stringValue ?? ".") else { return spec }
        return spec.with(risk: .external, note: "It is outside the project's folders or may hold secrets, so the user is asked.")
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let folder = tools.resolve(arguments["path"]?.stringValue ?? ".")
        let entries = try await tools.host.list(folder)
        return ToolResult(entries.isEmpty ? "The folder is empty." : entries.joined(separator: "\n"))
    }
}

private struct WriteFile: AgentKit.Tool {
    let tools: HostTools
    var spec: ToolSpec {
        ToolSpec(
            name: "write_file",
            description: "Write a whole file \(tools.whereText), creating it and its folders or replacing it. To change part of a file, use edit_file.",
            inputSchema: schema([("path", "string", "The file."), ("content", "string", "The file's new text.")], required: ["path", "content"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let path = tools.resolve(try string(arguments, "path"))
        let content = try string(arguments, "content")
        try await tools.host.write(Data(content.utf8), to: path)
        return ToolResult("Wrote \(path) (\(content.split(separator: "\n", omittingEmptySubsequences: false).count) lines).")
    }
}

private struct EditFile: AgentKit.Tool {
    let tools: HostTools
    var spec: ToolSpec {
        ToolSpec(
            name: "edit_file",
            description: "Change part of a file \(tools.whereText): replace old_text, which must occur exactly once (include enough lines around it), with new_text.",
            inputSchema: schema([
                ("path", "string", "The file."),
                ("old_text", "string", "The exact text to replace, as it is in the file."),
                ("new_text", "string", "What replaces it."),
            ], required: ["path", "old_text", "new_text"]),
            risk: .write
        )
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let path = tools.resolve(try string(arguments, "path"))
        let old = try string(arguments, "old_text")
        let new = try string(arguments, "new_text")
        let text = String(decoding: try await tools.host.read(path), as: UTF8.self)
        let edited = try FileEdit.replace(old, with: new, in: text)
        try await tools.host.write(Data(edited.utf8), to: path)
        return ToolResult("Edited \(path).")
    }
}

/// Replacing one exact piece of a file, refusing when it is missing or ambiguous rather than guessing.
public enum FileEdit {
    public static func replace(_ old: String, with new: String, in text: String) throws -> String {
        guard !old.isEmpty else { throw HostFailure("old_text is empty; to write a whole file, use write_file.") }
        let count = text.components(separatedBy: old).count - 1
        guard count > 0 else { throw HostFailure("old_text isn't in the file. Read the file and copy the text exactly.") }
        guard count == 1 else { throw HostFailure("old_text occurs \(count) times; include more lines around it so it occurs once.") }
        return text.replacingOccurrences(of: old, with: new)
    }
}

private struct RunShell: AgentKit.Tool {
    let tools: HostTools
    var spec: ToolSpec {
        switch tools.place {
        case .sandbox:
            // It changes only the sandbox's copy, so it may be allowed for an agent as a whole.
            ToolSpec(name: "shell", description: description, inputSchema: inputSchema, risk: .write)
        case .local, .ssh:
            ToolSpec(name: "shell", description: description + " The user approves every command.", inputSchema: inputSchema, risk: .external, alwaysAsks: true)
        }
    }

    private var description: String {
        "Run a command in a login shell \(tools.whereText), in the main repository unless told otherwise, such as git status or make test. Output is stdout and stderr together."
    }

    private var inputSchema: JSONValue {
        schema([
            ("command", "string", "The command line."),
            ("folder", "string", "Where to run it; the main repository when left out."),
            ("timeout_seconds", "integer", "Stop after this long; 120 when left out, at most 1800."),
        ], required: ["command"])
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let command = try string(arguments, "command")
        let folder = tools.resolve(arguments["folder"]?.stringValue ?? ".")
        let seconds = min(max(arguments["timeout_seconds"]?.intValue ?? 120, 1), 1800)
        // What it prints shows in the step as it comes.
        let result = try await ProcessRunner.$liveOutput.withValue(ToolProgress.report) {
            try await tools.host.run(command, in: folder, timeout: .seconds(seconds))
        }
        var text = clippedOutput(result.output)
        if result.timedOut { text += "\n[stopped after \(seconds) s]" }
        if result.status != 0 { text += "\n[exit status \(result.status)]" }
        return ToolResult(text.isEmpty ? "(no output)" : text, isError: result.status != 0)
    }
}
