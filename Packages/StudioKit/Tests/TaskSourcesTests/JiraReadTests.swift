import Foundation
import GRDB
import Secrets
import Store
import Testing
@testable import TaskSources

/// Opt in with an existing Jira source and its issue keys. Never log text, filenames or credentials.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_JIRA_READ_PROJECT"] != nil))
struct JiraReadTests {
    @Test func readExistingIssues() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let project = env["STUDIO_JIRA_READ_PROJECT"],
              let keys = env["STUDIO_JIRA_READ_KEYS"]?.split(separator: ","), !keys.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let url = URL.applicationSupportDirectory.appending(path: "AI Studio/studio.sqlite")
        var config = Configuration()
        config.readonly = true
        let db = try DatabaseQueue(path: url.path, configuration: config)
        let (source, servers) = try await db.read { db -> (TaskSourceConfig, [MCPServerConfig]) in
            let rows = try Row.fetchAll(db, sql: "SELECT taskSources, mcpServers FROM project WHERE name = ?", arguments: [project])
            guard rows.count == 1, let row = rows.first else { throw CocoaError(.fileReadNoSuchFile) }
            let sources = try JSONDecoder().decode([TaskSourceConfig].self, from: row["taskSources"])
            let jira = sources.filter {
                if case .jira(let site, _, _) = $0.kind { return $0.isEnabled && URL(string: site)?.scheme == "https" }
                return false
            }
            guard jira.count == 1, let source = jira.first else { throw CocoaError(.fileReadCorruptFile) }
            return (source, try JSONDecoder().decode([MCPServerConfig].self, from: row["mcpServers"]))
        }
        let reader: any ItemReader
        do {
            reader = try TaskSourceSync.reader(for: source, vault: KeychainVault(), transport: { request in
                guard request.httpMethod == "GET" else { throw URLError(.unsupportedURL) }
                return try await urlSessionTransport(request)
            }, atlassianMCP: AtlassianMCP.installed(), mcpServers: servers)
        } catch { throw URLError(.userAuthenticationRequired) }
        print(reader is JiraMCPIssues ? "Read-only MCP" : "REST")
        do {
            let direct = try TaskSourceSync.reader(for: source, vault: KeychainVault(), transport: { request in
                guard request.httpMethod == "GET" else { throw URLError(.unsupportedURL) }
                return try await urlSessionTransport(request)
            }, mcpServers: servers)
            try await compare(keys: keys, project: project, source: source, db: db, reader: reader, direct: direct)
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
    }

    private func compare(keys: [Substring], project: String, source: TaskSourceConfig, db: DatabaseQueue,
                         reader: any ItemReader, direct: any ItemReader) async throws {
        for key in keys {
            let reference = String(key)
            let (state, saved) = try await db.read { db -> (String?, [String: String]) in
                let tasks = try Row.fetchAll(db, sql: """
                    SELECT t.id, t.trackerState FROM task t JOIN project p ON t.projectID = p.id
                    WHERE p.name = ? AND json_extract(CAST(t.source AS TEXT), '$.item.reference') = ?
                    AND json_extract(CAST(t.source AS TEXT), '$.item.source') = ?
                    """, arguments: [project, reference, source.id.uuidString])
                guard tasks.count == 1, let task = tasks.first else { throw CocoaError(.fileReadNoSuchFile) }
                let taskID: Data = task["id"]
                let entries = try Data.fetchAll(db, sql: """
                    SELECT kind FROM taskEntry WHERE taskID = ?
                    AND json_type(CAST(kind AS TEXT), '$.trackerComment') IS NOT NULL
                    """, arguments: [taskID])
                var bodies: [String: String] = [:]
                for data in entries {
                    guard case .trackerComment(let id, _, let body) = try JSONDecoder().decode(TaskEntry.Kind.self, from: data),
                          bodies.updateValue(body, forKey: id) == nil else { throw CocoaError(.fileReadCorruptFile) }
                }
                return (task["trackerState"], bodies)
            }
            let current = try await reader.current(reference)
            #expect(current?.reference == reference)
            let comments = try await reader.comments(of: reference)
            #expect(current?.state == state)
            #expect(comments.count == saved.count)
            let sameIDs = Set(comments.map(\.id)) == Set(saved.keys)
            #expect(sameIDs)
            let original = try await direct.comments(of: reference)
            let matching = comments.allSatisfy { comment in
                original.contains { $0.id == comment.id && $0.body == comment.body }
            }
            #expect(original.count == comments.count)
            #expect(matching, "The two Jira readers disagree on comment IDs or contents.")
            let stale = comments.filter { saved[$0.id] != $0.body }.count
            print("Local comments awaiting refresh: \(stale)")
            let files = try await reader.attachments(of: reference)
            print("\(reference) state=\(current?.state ?? "—") comments=\(comments.count) attachments=\(files.count)")
        }
    }
}
