import AgentKit
import Foundation
import MCP

extension MCPValues {
    static func isAttachmentTool(_ name: String) -> Bool {
        name == "jira_download_attachments" || name == "confluence_download_attachment"
    }

    /// Atlassian embeds even XML as a blob. Keep the server's summary (including skipped files),
    /// list every URI before previews, and only emit binary data when a specific file was requested.
    static func attachments(_ parts: [MCP.Tool.Content], uri: String?, offset: Int) -> ToolResult {
        var resources: [Resource.Content] = []
        var notes: [MCP.Tool.Content] = []
        for part in parts {
            if case .resource(let file, _, _) = part { resources.append(file) }
            else { notes.append(part) }
        }
        let summary = text(of: notes)
        if let uri {
            resources = resources.filter { $0.uri == uri }
            guard resources.count == 1 else {
                return ToolResult("Attachment URI not uniquely available: \(uri)\n\(summary)", isError: true)
            }
        }
        guard !resources.isEmpty else { return ToolResult(summary) }
        var output = uri == nil ? summary : ""
        for file in resources {
            output += "\n\(file.uri) (\(file.mimeType ?? "unknown"))"
        }
        let limit = max(0, 48_000 - output.count) / resources.count
        for file in resources {
            let body: String
            let format: String
            if let value = file.text {
                body = value
                format = "text"
            } else if let blob = file.blob, let bytes = Data(base64Encoded: blob) {
                if let value = attachmentText(bytes) {
                    body = value
                    format = "text"
                } else if uri != nil {
                    body = blob
                    format = "base64"
                } else {
                    output += "\n\(file.uri): \(bytes.count) binary bytes, request with attachment_uri"
                    continue
                }
            } else {
                output += "\n\(file.uri): missing or invalid attachment data"
                continue
            }
            guard let start = body.index(body.startIndex, offsetBy: offset, limitedBy: body.endIndex) else {
                return ToolResult("Offset beyond end of attachment", isError: true)
            }
            let page = body[start...].prefix(limit)
            output += "\n[\(format) \(file.uri)]\n\(page)"
            if page.endIndex != body.endIndex {
                output += "\n[continue with attachment_uri=\(file.uri) attachment_offset=\(offset + page.count)]"
            }
        }
        return ToolResult(output)
    }

    private static func attachmentText(_ bytes: Data) -> String? {
        if bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) {
            return String(data: bytes, encoding: .utf16)
        }
        guard !bytes.contains(where: { $0 < 32 && ![9, 10, 13].contains($0) }) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}
