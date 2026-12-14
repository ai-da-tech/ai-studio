import AgentKit
import Foundation

/// What an agent asks for when it hands a server a job to do on its own at a set time.
public struct ServerJobRequest: Sendable, Equatable {
    public var name: String
    public var server: String
    public var folder: String
    public var runAt: Date
    public var deploy: String
    public var check: String
    public var rollback: String
}

/// `schedule_server_job`: an agent prepares a deploy for the night — the command, how to tell it worked, how to go
/// back — and the server runs it alone at the time. The user reads the three commands in the question the
/// permission gate asks, every time: they run unattended on a server.
public struct ServerJobTool: Tool {
    /// The SSH servers the user has, by the names the Servers page shows.
    let servers: [String]
    /// The project's own server, taken when the agent names none.
    let defaultServer: String?
    let schedule: @Sendable (ServerJobRequest) async throws -> String

    public init(servers: [String], defaultServer: String?, schedule: @escaping @Sendable (ServerJobRequest) async throws -> String) {
        self.servers = servers
        self.defaultServer = defaultServer
        self.schedule = schedule
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: "schedule_server_job",
            description: """
            Hands a server a job to run on its own at a set time, with the user's Mac off — a deploy at night. The \
            server runs `deploy` in `folder`, then `check` (it worked if that ends with status 0; tried several \
            times while a service comes up); if either fails it runs `rollback` and checks again. No agent runs \
            then, so the commands must be complete and need no input: find out the version deployed now and write \
            `rollback` to bring exactly that one back. Servers: \(servers.isEmpty ? "none are set up" : servers.joined(separator: ", ")). \
            The outcome shows in AI Studio's Feed when the Mac is next on. The user approves every job.
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "description": .string("What the job is, in a few words, such as “Release 2.4 to production”.")]),
                    "server": .object(["type": .string("string"), "description": .string("One of the servers listed; the project's own when left out.")]),
                    "folder": .object(["type": .string("string"), "description": .string("Where the commands run on the server; ~/ is its home. ~ when left out.")]),
                    "at": .object(["type": .string("string"), "description": .string("When, as ISO 8601 with a time zone, such as 2026-12-15T03:00:00+03:00.")]),
                    "deploy": .object(["type": .string("string"), "description": .string("The shell command that deploys.")]),
                    "check": .object(["type": .string("string"), "description": .string("A shell command that ends with status 0 only if the deploy worked, such as a curl -fsS of a health address.")]),
                    "rollback": .object(["type": .string("string"), "description": .string("The shell command that brings the version before back.")]),
                ]),
                "required": .array([.string("name"), .string("at"), .string("deploy")]),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    /// The request in the arguments, or what is wrong with them.
    func request(_ arguments: JSONValue, now: Date = .now) -> Result<ServerJobRequest, ToolProblem> {
        func text(_ key: String) -> String { (arguments[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = text("name"), deploy = text("deploy")
        guard !name.isEmpty, !deploy.isEmpty else { return .failure(ToolProblem("Give the job's name and its deploy command.")) }
        let server = text("server").isEmpty ? (defaultServer ?? "") : text("server")
        guard !server.isEmpty else { return .failure(ToolProblem("Say which server: \(servers.joined(separator: ", ")).")) }
        guard servers.contains(server) else { return .failure(ToolProblem("There is no server “\(server)”. The servers: \(servers.joined(separator: ", ")).")) }
        let formatter = ISO8601DateFormatter()
        var date = formatter.date(from: text("at"))
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = formatter.date(from: text("at"))
        }
        guard let date else { return .failure(ToolProblem("Give the time as ISO 8601 with a time zone, such as 2026-12-15T03:00:00+03:00.")) }
        guard date > now else { return .failure(ToolProblem("That time has passed; it is now \(ISO8601DateFormatter().string(from: now)).")) }
        return .success(ServerJobRequest(name: name, server: server, folder: text("folder").isEmpty ? "~" : text("folder"), runAt: date,
                                         deploy: deploy, check: text("check"), rollback: text("rollback")))
    }

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        switch request(arguments) {
        case .failure(let problem): return ToolResult(problem.message, isError: true)
        case .success(let request):
            do { return ToolResult(try await schedule(request)) } catch { return ToolResult(error.localizedDescription, isError: true) }
        }
    }

    struct ToolProblem: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }
}
