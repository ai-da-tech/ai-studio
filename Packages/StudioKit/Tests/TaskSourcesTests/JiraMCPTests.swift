import AgentKit
import Foundation
import Network
import Secrets
import Store
import Synchronization
import Testing
@testable import TaskSources

private func project(_ database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/jira-mcp-\(UUID().uuidString)"))
}

@Suite struct JiraMCPTests {
    /// The reader asks atlassian-mcp's tools and reads its simplified issues; green means done.
    @Test func issuesComeThroughTheServersTools() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let calls = Mutex<[String]>([])
        let issues = Mutex<[[String: Any]]>([
            ["key": "OPS-4", "summary": "Rotate keys", "description": "Every 90 days.", "status": ["name": "In Progress", "category": "In Progress", "color": "yellow"]],
        ])
        let call: MCPToolCall = { tool, arguments in
            calls.withLock { $0.append("\(tool) \(arguments["jql"]?.stringValue ?? arguments["issue_key"]?.stringValue ?? "")") }
            let body: Any = switch tool {
            case "jira_search": ["issues": issues.withLock { $0 }]
            default: ["key": "OPS-4", "summary": "Rotate keys", "status": ["name": "Готово", "category": "Готово", "color": "green"]]
            }
            return ToolResult(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS ORDER BY created DESC"))
        let reader = JiraMCPIssues(site: URL(string: "https://acme.atlassian.net")!, jql: "project = OPS ORDER BY created DESC", call: call)

        let task = try #require(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks).created.first)
        #expect(task.title == "Rotate keys")
        #expect(task.details == "Every 90 days.\n\nJira issue OPS-4: https://acme.atlassian.net/browse/OPS-4")
        #expect(calls.withLock { $0 } == ["jira_search (project = OPS) AND statusCategory != Done ORDER BY created DESC"])

        // Done in a Russian-speaking Jira: the colour tells, not the name.
        issues.withLock { $0 = [] }
        #expect(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks).closed == 1)
        #expect(calls.withLock { $0.last } == "jira_get_issue OPS-4")
    }

    @Test func aToolErrorIsTheSyncsError() async throws {
        let reader = JiraMCPIssues(site: URL(string: "https://acme.atlassian.net")!, jql: "", call: { _, _ in
            ToolResult("Jira API error (HTTP 401): Unauthorized", isError: true)
        })
        await #expect(throws: TaskSourceError("atlassian-mcp: Jira API error (HTTP 401): Unauthorized")) { try await reader.open() }
    }

    /// The real atlassian-mcp over stdio against a Jira stand-in on this Mac: start, handshake, search, read.
    @Test(.enabled(if: AtlassianMCP.installed() != nil)) func theRealServerReadsAJiraStandIn() async throws {
        let jira = try await JiraStandIn.start()
        defer { jira.stop() }
        let database = try StudioDatabase()
        let project = try project(database)
        let vault = MemoryVault()
        let site = "http://127.0.0.1:\(jira.port)"
        try vault.save("token", as: TaskSourceSync.jiraTokenAccount(site: site, email: "me@acme.com"))
        let source = TaskSourceConfig(kind: .jira(site: site, email: "me@acme.com", jql: "project = OPS"))
        let result = try await TaskSourceSync.run(source, project: project.id, tasks: database.tasks, vault: vault, atlassianMCP: AtlassianMCP.installed())
        let task = try #require(result.created.first)
        #expect(task.title == "Rotate keys")
        #expect(task.details.hasPrefix("Every 90 days."))
        #expect(jira.paths.contains("POST /rest/api/3/search/jql"))
    }
}

/// Answers Jira's search with one issue, over plain HTTP on a free port.
private final class JiraStandIn: Sendable {
    let listener: NWListener
    let port: UInt16
    let log: Log
    var paths: [String] { log.paths.withLock { $0 } }

    private init(listener: NWListener, port: UInt16, log: Log) {
        self.listener = listener
        self.port = port
        self.log = log
    }

    static func start() async throws -> JiraStandIn {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = Mutex<CheckedContinuation<UInt16, any Error>?>(nil)
        let log = Log()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.serve(connection, log: log)
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.withLock { $0?.resume(returning: listener.port?.rawValue ?? 0); $0 = nil }
            case .failed(let error): ready.withLock { $0?.resume(throwing: error); $0 = nil }
            default: break
            }
        }
        let port = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.start(queue: .global())
        }
        return JiraStandIn(listener: listener, port: port, log: log)
    }

    /// What the handler records, shared with the stand-in.
    final class Log: Sendable {
        let paths = Mutex<[String]>([])
    }

    func stop() { listener.cancel() }

    private static func serve(_ connection: NWConnection, log: Log, buffer: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, _ in
            var buffer = buffer + (data ?? Data())
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if !done { serve(connection, log: log, buffer: buffer) }
                return
            }
            let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard buffer.count - headerEnd.upperBound >= length else {
                serve(connection, log: log, buffer: buffer)
                return
            }
            let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1].split(separator: "?")[0]) : ""
            log.paths.withLock { $0.append("\(parts.first ?? "") \(path)") }
            let body = path == "/rest/api/3/search/jql"
                ? #"{"issues":[{"key":"OPS-4","self":"x","fields":{"summary":"Rotate keys","description":"Every 90 days.","status":{"name":"In Progress","statusCategory":{"name":"In Progress","colorName":"yellow"}}}}]}"#
                : #"{}"#
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            buffer = Data()
        }
    }
}
