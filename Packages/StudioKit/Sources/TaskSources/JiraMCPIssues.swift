import AgentKit
import Foundation
import MCPKit
import Store

/// Calls one tool of an MCP server and returns its result.
public typealias MCPToolCall = @Sendable (_ tool: String, _ arguments: JSONValue) async throws -> ToolResult
/// Calls one tool of an MCP server and returns the files in its answer.
public typealias MCPFilesCall = @Sendable (_ tool: String, _ arguments: JSONValue) async throws -> [MCPFile]

/// A Jira source's issues through atlassian-mcp (github.com/rtmo0/mcp-atlassian): its `jira_search` and
/// `jira_get_issue`, so its cache, retries and project filter apply.
struct JiraMCPIssues: ItemReader {
    let site: URL
    let jql: String
    let call: MCPToolCall
    /// The issue's attachments through `jira_download_attachments`.
    var files: MCPFilesCall?
    /// Original Atlassian documents for comments whose Markdown conversion can lose structure.
    var originalComments: (@Sendable (String) async throws -> [TrackerComment])?
    /// Stops the server once the sync is over.
    var stop: @Sendable () async -> Void = {}
    /// The account the server reads with, asked once through `jira_get_user_profile`.
    let me = JiraMe()
    var knowsMine: Bool { true }

    private func mine(_ issue: [String: Any]) async -> Bool? {
        await me.isMine(issue["assignee"], look: look)
    }

    /// Who the account is, asked once.
    func myself() async -> JiraPerson? { await me.person(look) }

    private var look: @Sendable () async throws -> JiraPerson {
        { [call] in
            let result = try await call("jira_get_user_profile", .object(["user_identifier": .string("currentUser()")]))
            guard !result.isError, let found = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any],
                  let person = (found["user"] as? [String: Any]).flatMap(JiraPerson.init) else {
                throw TaskSourceError("atlassian-mcp didn’t say who the account is.")
            }
            return person
        }
    }

    /// The issue with whether it is the user's own.
    private func mineItem(_ issue: [String: Any]) async -> SourceItem? {
        guard var item = item(issue) else { return nil }
        item.isMine = await mine(issue)
        return item
    }

    static let fields = JiraIssues.fields

    func open() async throws -> [SourceItem] {
        var items: [SourceItem] = []
        // jira_search returns 50 at most; two pages make the 100 the REST reader takes.
        for start in [0, 50] {
            let page = try await search(start: start)
            items += page
            if page.count < 50 { break }
        }
        return items
    }

    private func search(start: Int) async throws -> [SourceItem] {
        let result = try await call("jira_search", .object([
            "jql": .string(JiraIssues.openQuery(jql)), "fields": .string(Self.fields),
            "limit": .number(50), "start_at": .number(Double(start)),
        ]))
        guard !result.isError else { throw TaskSourceError(Self.message(result.content)) }
        let found = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any]
        var items: [SourceItem] = []
        for issue in found?["issues"] as? [[String: Any]] ?? [] {
            if let item = await mineItem(issue) { items.append(item) }
        }
        return items
    }

    func current(_ reference: String) async throws -> SourceItem? {
        let result = try await call("jira_get_issue", .object([
            "issue_key": .string(reference), "fields": .string(Self.fields), "comment_limit": .number(0),
        ]))
        if result.isError {
            // A deleted or moved issue: the task's item is gone.
            if result.content.contains("404") || result.content.localizedCaseInsensitiveContains("does not exist") { return nil }
            throw TaskSourceError(Self.message(result.content))
        }
        guard let issue = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any] else { return nil }
        return await mineItem(issue)
    }

    func close() async { await stop() }

    /// atlassian-mcp's simplified issue: `key`, `summary`, `description` as text, `status` with its category's
    /// colour — green for done, whatever language Jira speaks.
    func item(_ issue: [String: Any]) -> SourceItem? {
        guard let key = issue["key"] as? String, !key.isEmpty, let summary = issue["summary"] as? String else { return nil }
        let url = site.appending(path: "browse/\(key)").absoluteString
        let description = (issue["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = issue["status"] as? [String: Any]
        let color = status?["color"] as? String
        // Jira paints its categories: blue-grey to do, yellow in progress, green done.
        let phase: TrackerPhase? = switch color {
        case "blue-gray", "medium-gray": .toDo
        case "yellow": .inProgress
        case "green": .done
        default: nil
        }
        var item = SourceItem(reference: key, title: summary,
                          details: (description.isEmpty ? "" : description + "\n\n") + "Jira issue \(key): \(url)",
                          url: url, isOpen: color != "green", state: status?["name"] as? String, phase: phase)
        item.attachmentNames = TrackerAttachment.names(issue["attachments"])
        return item
    }

    private static func message(_ content: String) -> String {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return "atlassian-mcp: " + (text.isEmpty ? "the call failed." : text)
    }
}

/// Where atlassian-mcp is installed, the same places AI Studio looks for MCP servers' programs.
public enum AtlassianMCP {
    public static let command = "atlassian-mcp"

    public static func installed() -> URL? { MCPProgram.atlassian.installed() }

    /// The server for one Jira site and user: read-only for a task source, with its write tools for a report.
    static func connection(executable: URL, site: URL, email: String, token: String, readOnly: Bool = true) -> MCPConnection {
        MCPConnection(config: MCPServerConfig(name: "atlassian", transport: .stdio(
            command: executable.path(percentEncoded: false), args: ["stdio"],
            env: ["JIRA_URL": site.absoluteString, "JIRA_USERNAME": email, "JIRA_API_TOKEN": token, "READ_ONLY_MODE": readOnly ? "true" : "false"]
        )))
    }
}
