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
    @Test(.enabled(if: AtlassianMCP.installed() != nil)) func installedServerReadsXMLFromStandIn() async throws {
        let jira = try await JiraStandIn.start()
        defer { jira.stop() }
        let site = try #require(URL(string: "http://127.0.0.1:\(jira.port)"))
        let connection = AtlassianMCP.connection(executable: try #require(AtlassianMCP.installed()), site: site,
                                                 email: "me@example.com", token: "test")
        try await connection.connect()
        defer { Task { await connection.stop() } }
        let result = try await connection.call("jira_download_attachments", arguments: .object(["issue_key": .string("OPS-4")]))
        #expect(!result.isError)
        #expect(result.content.contains("config.xml"))
        #expect(result.content.contains("<config>test</config>"))
    }

    @Test func syncIncludesUnmentionedFilesWithoutOverwritingLocalCopies() async throws {
        let database = try StudioDatabase()
        let owner = try project(database)
        let site = "https://acme.atlassian.net"
        let source = TaskSourceConfig(kind: .jira(site: site, email: "me@acme.com", jql: "project = OPS"))
        let downloads = Mutex(0)
        let reader = JiraMCPIssues(site: URL(string: site)!, jql: "project = OPS", call: { tool, args in
            guard tool == "jira_search" else { return ToolResult("{}") }
            #expect(args.objectValue?["fields"]?.stringValue?.contains("attachment") == true)
            return ToolResult(#"{"issues":[{"key":"OPS-4","summary":"Files","attachments":[{"filename":"data.xml"},{"filename":"raw.bin"},{"filename":"../escape"}]}]}"#)
        }, files: { tool, args in
            #expect(tool == "jira_download_attachments" && args.objectValue?["issue_key"]?.stringValue == "OPS-4")
            downloads.withLock { $0 += 1 }
            return [.init(name: "data.xml", mimeType: "application/xml", data: Data("<root/>".utf8)),
                    .init(name: "raw.bin", mimeType: nil, data: Data([0, 255])),
                    .init(name: "../escape", mimeType: nil, data: Data([1]))]
        })
        let result = try await TaskSourceSync.sync(with: reader, source: source, project: owner.id, tasks: database.tasks)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([42]).write(to: folder.appending(path: "raw.bin"))
        for _ in 0..<2 {
            await TaskSourceSync.syncAttachments(with: reader, source: source, project: owner.id, tasks: database.tasks,
                                                  listed: result.attachmentNames, folder: { _ in folder })
        }
        #expect(downloads.withLock { $0 } == 1)
        #expect(try Data(contentsOf: folder.appending(path: "data.xml")) == Data("<root/>".utf8))
        #expect(try Data(contentsOf: folder.appending(path: "raw.bin")) == Data([42]))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "escape").path))
    }

    @Test func manualRefreshRestoresDeletedJiraCardsWithoutHandingThemOff() async throws {
        let database = try StudioDatabase()
        let owner = try project(database)
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS"))
        let reader = JiraMCPIssues(site: URL(string: "https://acme.atlassian.net")!, jql: "project = OPS") { tool, _ in
            guard tool == "jira_search" else { return ToolResult("{}") }
            return ToolResult(#"{"issues":[{"key":"OPS-4","summary":"Updated title","status":{"name":"Open","color":"blue"}}]}"#)
        }
        let tasks = database.tasks
        let first = try await TaskSourceSync.sync(with: reader, source: source, project: owner.id, tasks: tasks)
        let original = try #require(first.created.first)
        try tasks.remove(original.id)
        _ = try await TaskSourceSync.sync(with: reader, source: source, project: owner.id, tasks: tasks)
        #expect(try tasks.tasks(in: owner.id).isEmpty)
        let manual = try await TaskSourceSync.sync(with: reader, source: source, project: owner.id, tasks: tasks, restoreDismissed: true)
        let card = try #require(try tasks.tasks(from: source.id, in: owner.id)["OPS-4"])
        #expect(card.id != original.id)
        #expect(manual.created.isEmpty)
        #expect(manual.restored == [card.id])
        #expect(try tasks.dismissed(from: source.id).isEmpty)
        _ = try await TaskSourceSync.sync(with: reader, source: source, project: owner.id, tasks: tasks, restoreDismissed: true)
        #expect(try tasks.tasks(in: owner.id).count == 1)
    }

    /// The reader asks atlassian-mcp's tools and reads its simplified issues; green means done.
    @Test func issuesComeThroughTheServersTools() async throws {
        let database = try StudioDatabase()
        let project = try project(database)
        let calls = Mutex<[String]>([])
        let issues = Mutex<[[String: Any]]>([
            ["key": "OPS-4", "summary": "Rotate keys", "description": "Every 90 days.", "status": ["name": "In Progress", "category": "In Progress", "color": "yellow"],
             "assignee": ["display_name": "Me", "account_id": "me-1"]],
        ])
        let call: MCPToolCall = { tool, arguments in
            calls.withLock { $0.append("\(tool) \(arguments["jql"]?.stringValue ?? arguments["issue_key"]?.stringValue ?? "")") }
            let body: Any = switch tool {
            case "jira_search": ["issues": issues.withLock { $0 }]
            case "jira_get_user_profile": ["success": true, "user": ["display_name": "Me", "account_id": "me-1"]]
            default: ["key": "OPS-4", "summary": "Rotate keys", "status": ["name": "Готово", "category": "Готово", "color": "green"]]
            }
            return ToolResult(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "project = OPS ORDER BY created DESC"))
        let reader = JiraMCPIssues(site: URL(string: "https://acme.atlassian.net")!, jql: "project = OPS ORDER BY created DESC", call: call)

        let task = try #require(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks,
                                                              settings: TrackerSyncSettings()).created.first)
        #expect(task.title == "Rotate keys")
        #expect(task.details == "Every 90 days.\n\nJira issue OPS-4: https://acme.atlassian.net/browse/OPS-4")
        #expect(calls.withLock { $0 } == ["jira_search (project = OPS) AND statusCategory != Done ORDER BY created DESC", "jira_get_user_profile "])
        // Assigned to the account the server reads with: mine.
        #expect(try database.tasks.tasks(from: source.id, in: project.id)["OPS-4"]?.trackerMine == true)

        // Done in a Russian-speaking Jira: the colour tells, not the name — once the source follows the tracker's
        // statuses; without it the tracker sets none.
        issues.withLock { $0 = [] }
        #expect(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks,
                                              settings: TrackerSyncSettings()).closed == 0)
        #expect(try database.tasks.tasks(from: source.id, in: project.id)["OPS-4"]?.status == .queued)
        #expect(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks,
                                              settings: TrackerSyncSettings(isOn: true)).closed == 0)
        #expect(try await TaskSourceSync.sync(with: reader, source: source, project: project.id, tasks: database.tasks,
                                              settings: TrackerSyncSettings(isOn: true, states: [.done: "Готово"])).closed == 1)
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

    /// The report through the real atlassian-mcp's write tools: the transitions read, the move made with its comment.
    @Test(.enabled(if: AtlassianMCP.installed() != nil)) func theRealServerReportsToAJiraStandIn() async throws {
        let jira = try await JiraStandIn.start()
        defer { jira.stop() }
        let site = "http://127.0.0.1:\(jira.port)"
        let vault = MemoryVault()
        try vault.save("token", as: TaskSourceSync.jiraTokenAccount(site: site, email: "me@acme.com"))
        let source = TaskSourceConfig(kind: .jira(site: site, email: "me@acme.com", jql: "project = OPS"))
        let writer = try #require(try TaskSourceReport.writer(for: source, vault: vault, atlassianMCP: AtlassianMCP.installed()))
        let outcomes = try await writer.outcomes(of: "OPS-4")
        #expect(outcomes == [TrackerOutcome(id: "31", name: "Done", isDone: true)])
        try await writer.report("OPS-4", comment: "Fixed.", outcome: outcomes[0])
        try await writer.report("OPS-4", comment: "And a note.", outcome: nil)
        await writer.close()
        #expect(jira.paths.contains("POST /rest/api/3/issue/OPS-4/transitions"))
        #expect(jira.paths.contains("POST /rest/api/3/issue/OPS-4/comment"))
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
            case .ready:
                log.port.withLock { $0 = listener.port?.rawValue ?? 0 }
                ready.withLock { $0?.resume(returning: listener.port?.rawValue ?? 0); $0 = nil }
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
        let port = Mutex<UInt16>(0)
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
            let method = parts.first.map(String.init) ?? ""
            let body = switch (method, path) {
            case ("GET", "/rest/api/3/issue/OPS-4"):
                #"{"fields":{"attachment":[{"id":"7","filename":"config.xml","mimeType":"application/xml","content":"http://127.0.0.1:\#(log.port.withLock { $0 })/files/7"}]}}"#
            case ("GET", "/files/7"):
                "<config>test</config>"
            case ("POST", "/rest/api/3/search/jql"):
                #"{"issues":[{"key":"OPS-4","self":"x","fields":{"summary":"Rotate keys","description":"Every 90 days.","status":{"name":"In Progress","statusCategory":{"name":"In Progress","colorName":"yellow"}}}}]}"#
            case ("GET", "/rest/api/3/issue/OPS-4/transitions"):
                #"{"transitions":[{"id":"31","name":"Done","to":{"name":"Done"}}]}"#
            case ("POST", "/rest/api/3/issue/OPS-4/comment"):
                #"{"id":"100","created":"2026-11-30T12:00:00.000+0000"}"#
            default:
                ""
            }
            // A transition answers 204 with nothing.
            let status = body.isEmpty ? "204 No Content" : "200 OK"
            let response = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            buffer = Data()
        }
    }
}

@Test func jiraOriginalFormattingKeepsOnlyMCPCommentIDs() async throws {
    let reader = JiraMCPIssues(site: URL(string: "https://example.invalid")!, jql: "", call: { _, _ in
        ToolResult(#"{"comments":[{"id":"7","body":"@@User","author":{"display_name":"Author"}},{"id":"9","body":"Plain"}]}"#)
    }, originalComments: { _ in
        [TrackerComment(id: "8", author: "Other", body: "Excluded"),
         TrackerComment(id: "7", author: "Other", body: "@User")]
    })
    let result = try await reader.comments(of: "OPS-1")
    #expect(result.map(\.id) == ["7", "9"])
    #expect(result.map(\.body) == ["@User", "Plain"])
    #expect(result.first?.author == "Author")
    var fallback = reader
    fallback.originalComments = { _ in throw URLError(.timedOut) }
    #expect(try await fallback.comments(of: "OPS-1").first?.body == "@@User")
}
