import AgentKit
import AppKit

public struct ReadClipboardTool: Tool {
    public let spec = ToolSpec(
        name: "read_clipboard",
        description: "Read the text on the clipboard.",
        inputSchema: schema([], required: []),
        risk: .read
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let text = await MainActor.run { NSPasteboard.general.string(forType: .string) }
        return ToolResult(text.map { truncated($0) } ?? "The clipboard holds no text.")
    }
}

public struct WriteClipboardTool: Tool {
    public let spec = ToolSpec(
        name: "write_clipboard",
        description: "Put text on the clipboard, replacing what is there.",
        inputSchema: schema([("text", "string", "The text to copy.")], required: ["text"]),
        risk: .write
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        guard let text = arguments["text"]?.stringValue else { throw ToolFailure("Missing argument: text.") }
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        return ToolResult("Copied \(text.count) characters.")
    }
}
