import AgentKit
import Foundation
import MCP
import Store

/// An MCP server's tool as an agent tool: named after its server, with a risk from the tool's annotations.
public struct MCPTool: AgentKit.Tool {
    public let spec: ToolSpec
    /// The server's name, as the project's settings give it.
    public let server: String
    let toolName: String
    let connection: any MCPToolHost

    init(_ tool: MCP.Tool, server: String, name: String, connection: any MCPToolHost) {
        self.toolName = tool.name
        self.server = server
        self.connection = connection
        let about = [tool.title, tool.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ". ")
        var schema = (try? MCPValues.json(from: tool.inputSchema))?.objectValue ?? ["type": .string("object")]
        if MCPValues.isAttachmentTool(tool.name) {
            var properties = schema["properties"]?.objectValue ?? [:]
            properties["attachment_uri"] = .object(["type": .string("string"), "description": .string("Exact URI from a previous result. Return only this file, including binary data as base64.")])
            properties["attachment_offset"] = .object(["type": .string("integer"), "minimum": .number(0), "description": .string("Continue the selected file at the character offset returned by the previous call.")])
            schema["properties"] = .object(properties)
        }
        spec = ToolSpec(
            name: name,
            description: "[\(server)] " + (about.isEmpty ? tool.name : about),
            inputSchema: .object(schema),
            risk: Self.readsOnly(tool.name, on: connection.config) ? .read : Self.risk(of: tool.annotations)
        )
    }

    /// Apple's Xcode bridge (`xcrun mcpbridge`, Xcode 26.3+) marks none of its tools; these only read — the project's
    /// files, schemes and targets, build settings and log, tests listed, compiler issues, documentation, crash and
    /// performance reports — so they don't ask. Building, running, testing and editing do.
    static let xcodeReadOnly: Set<String> = [
        "DocumentationSearch", "GetBuildLog", "GetConsoleOutput", "GetCrashIssueLogs", "GetFieldPerformanceIssueLogs",
        "GetFileCompilerFlags", "GetTargetBuildSettings", "GetTestList", "GetTopCrashIssues", "GetTopFieldPerformanceIssues",
        "StringCatalogContext", "StringCatalogRead", "XcodeGlob", "XcodeGrep", "XcodeLS", "XcodeListRunDestinations",
        "XcodeListSchemes", "XcodeListTargets", "XcodeListTemplates", "XcodeListTestPlans", "XcodeListWorkspaces",
        "XcodeRead", "XcodeRefreshCodeIssuesInFile",
    ]

    static func readsOnly(_ tool: String, on server: MCPServerConfig) -> Bool {
        server.isXcodeBridge && xcodeReadOnly.contains(tool)
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        try await connection.call(toolName, arguments: arguments)
    }

    /// A server's tools are loaded when the agent needs them, once there are many.
    public var deferrable: Bool { true }

    /// The risk a tool's annotations claim, read as MCP defines their defaults: a tool changes things unless
    /// it says it only reads, and reaches the outside world unless it says it doesn't.
    static func risk(of annotations: MCP.Tool.Annotations) -> ToolRisk {
        if annotations.readOnlyHint == true { return .read }
        if annotations.openWorldHint == false { return .write }
        return .external
    }

    /// `server_tool`, kept to what model APIs accept in a tool name: letters, digits, `_` and `-`, at most 64.
    static func name(server: String, tool: String) -> String {
        let clean = { (text: String) in
            String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
        }
        return String((clean(server) + "_" + clean(tool)).prefix(64))
    }
}

/// Moves JSON between AgentKit's values and MCP's, and turns a tool's content into text for the model.
enum MCPValues {
    static func mcp(from json: JSONValue) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(json))
    }

    static func json(from value: Value) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    /// The parts that carry bytes: an image, or a resource with a blob. Named by the `filename` or `name` in its
    /// metadata, else by its URI's last part.
    static func files(of content: [MCP.Tool.Content]) -> [MCPFile] {
        content.enumerated().compactMap { index, part in
            switch part {
            case .image(let data, let mimeType, _, let meta):
                guard let bytes = Data(base64Encoded: data) else { return nil }
                return MCPFile(name: name(meta: meta, uri: nil) ?? "image-\(index + 1)", mimeType: mimeType, data: bytes)
            case .resource(let resource, _, let meta):
                guard let bytes = resource.text.map({ Data($0.utf8) }) ?? resource.blob.flatMap({ Data(base64Encoded: $0) }) else { return nil }
                return MCPFile(name: name(meta: resource._meta ?? meta, uri: resource.uri) ?? "file-\(index + 1)", mimeType: resource.mimeType, data: bytes)
            default:
                return nil
            }
        }
    }

    private static func name(meta: Metadata?, uri: String?) -> String? {
        for key in ["filename", "fileName", "name", "title"] {
            if let value = meta?[key]?.stringValue, !value.isEmpty { return value }
        }
        guard let uri, let last = uri.split(separator: "/").last.map(String.init), !last.isEmpty else { return nil }
        return last.removingPercentEncoding ?? last
    }

    /// Text parts as they are; images, audio and links as a short note, since the model gets text here.
    static func text(of content: [MCP.Tool.Content], limit: Int = 50_000) -> String {
        let parts = content.map { part -> String in
            switch part {
            case .text(let text, _, _): compactJSON(text)
            case .image(let data, let mimeType, _, _): "[image, \(mimeType), \(data.count * 3 / 4) bytes]"
            case .audio(let data, let mimeType, _, _): "[audio, \(mimeType), \(data.count * 3 / 4) bytes]"
            case .resource(let resource, _, _): resource.text ?? "[resource \(resource.uri)]"
            case .resourceLink(let uri, let name, _, _, _, _): "[\(name): \(uri)]"
            }
        }
        return clip(parts.joined(separator: "\n"), limit: limit)
    }

    /// Pretty-printed JSON as one line: servers often indent it, and the spaces are a third of what the model reads.
    static func compactJSON(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 200, trimmed.contains("\n"), let first = trimmed.first, first == "{" || first == "[",
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let compact = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys]),
              compact.count < data.count,
              let result = String(data: compact, encoding: .utf8) else { return text }
        return result
    }

    /// A long answer keeps its beginning and its end, where logs and listings put what matters, and says how much
    /// was left out between them.
    static func clip(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let tail = limit / 4
        let head = limit - tail
        return String(text.prefix(head)) + "\n[… \(text.count - limit) characters cut by AI Studio …]\n" + String(text.suffix(tail))
    }
}

/// A file a tool answered with.
public struct MCPFile: Sendable, Equatable {
    public let name: String
    public let mimeType: String?
    public let data: Data

    public init(name: String, mimeType: String?, data: Data) {
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }
}
