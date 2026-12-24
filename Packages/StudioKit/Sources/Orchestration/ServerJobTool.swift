import AgentKit
import Foundation
import Store

/// What an agent asks for when it hands a server a job to do on its own at a set time.
public struct ServerJobRequest: Sendable, Equatable {
    public var name: String
    public var server: String
    public var folder: String
    public var runAt: Date
    public var deploy: String
    public var check: String
    public var rollback: String
    public var preflight: String
    public var release: GitLabRelease?
    public var timing: ServerTiming?
}

/// `schedule_server_job`: an agent prepares a deploy for the night — the command, how to tell it worked, how to go
/// back — and the server runs it alone at the time. The permission gate always asks because an optional
/// access probe runs immediately and the remaining commands run unattended.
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
            Only when the user explicitly asks to create a server job or schedule work. Even 'now' creates a saved \
            job in Automations. Never use this as a substitute for SSH, diagnostics or a one-off status check. \
            Hands a server a job to run on its own at a set time, with the user's Mac off — a deploy at night. The \
            server runs `deploy` in `folder`, then `check` (it worked if that ends with status 0; tried several \
            times while a service comes up); if either fails it runs `rollback` and checks again. No agent runs \
            then, so the commands must be complete and need no input: find out the version deployed now and write \
            `rollback` to bring exactly that one back. Servers: \(servers.isEmpty ? "none are set up" : servers.joined(separator: ", ")). \
            The user approves every job. Optional preflight runs immediately on approval, before scheduling. \
            Use only a non-mutating access check. For GitHub Actions or GitLab releases supply release_provider, release_profile, release_project, service, environment, target_tag and previous_tag \
            instead of shell commands. This invokes the server's trusted release profile with automatic rollback. \
            The outcome shows in AI Studio's Feed when the Mac is next on.
            """,
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "description": .string("What the job is, in a few words, such as “Release 2.4 to production”.")]),
                    "server": .object(["type": .string("string"), "description": .string("One of the servers listed; the project's own when left out.")]),
                    "folder": .object(["type": .string("string"), "description": .string("Where the commands run on the server; ~/ is its home. ~ when left out.")]),
                    "at": .object(["type": .string("string"), "description": .string("First start in ISO 8601 with offset, or 'now' for one immediate SSH command. Releases require a future time.")]),
                    "weekdays": .object(["type": .string("string"), "description": .string("Optional recurring SSH schedule. Comma-separated ISO weekdays 1 (Mon) to 7 (Sun). Requires time_zone, a matching first start and systemd. Omit for one run.")]),
                    "time_zone": .object(["type": .string("string"), "description": .string("IANA zone for weekdays, e.g. Europe/Moscow.")]),
                    "deploy": .object(["type": .string("string"), "description": .string("The shell command that deploys.")]),
                    "release_provider": .object(["type": .string("string"), "enum": .array([.string("gitlab"), .string("github")])]),
                    "release_profile": .object(["type": .string("string"), "description": .string("Server-side release profile name. Never pass a token.")]),
                    "release_project": .object(["type": .string("string"), "description": .string("Exact GitLab path or GitHub owner/repository.")]),
                    "service": .object(["type": .string("string"), "description": .string("Exact service from the server profile.")]),
                    "environment": .object(["type": .string("string"), "description": .string("Exact environment from the server profile.")]),
                    "target_tag": .object(["type": .string("string"), "description": .string("Target container tag.")]),
                    "previous_tag": .object(["type": .string("string"), "description": .string("Expected currently deployed container tag.")]),
                    "preflight": .object(["type": .string("string"), "description": .string("Optional access probe executed NOW after approval. Exit 0 to allow scheduling. Never deploy or change state here.")]),
                    "check": .object(["type": .string("string"), "description": .string("A shell command that ends with status 0 only if the deploy worked, such as a curl -fsS of a health address.")]),
                    "rollback": .object(["type": .string("string"), "description": .string("The shell command that brings the version before back.")]),
                ]),
                "required": .array([.string("name"), .string("at")]),
            ]),
            risk: .external,
            alwaysAsks: true
        )
    }

    /// The request in the arguments, or what is wrong with them.
    func request(_ arguments: JSONValue, now: Date = .now) -> Result<ServerJobRequest, ToolProblem> {
        func text(_ key: String) -> String { (arguments[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = text("name"), deploy = text("deploy")
        let profile = text("release_profile"), target = text("target_tag"), previous = text("previous_tag")
        var release: GitLabRelease?
        let fields = [profile, target, previous, text("release_project"), text("service"), text("environment")]
        // An empty or blank string is the same as the field left out.
        let givenProvider = !text("release_provider").isEmpty
        if givenProvider || fields.contains(where: { !$0.isEmpty }) {
            let provider = GitLabRelease.Provider(rawValue: text("release_provider"))
            guard !givenProvider || provider != nil else {
                return .failure(ToolProblem("Choose github or gitlab for release_provider."))
            }
            guard fields.allSatisfy({ !$0.isEmpty }), previous != target,
                  ["deploy", "check", "rollback", "preflight", "folder"].allSatisfy({ text($0).isEmpty }) else {
                return .failure(ToolProblem("Supply a profile, project, service, environment and two distinct tags without shell commands or folder."))
            }
            release = GitLabRelease(profile: profile, target: target, previous: previous, provider: provider)
            release?.expectedProject = text("release_project")
            release?.expectedService = text("service")
            release?.expectedEnvironment = text("environment")
        }
        guard !name.isEmpty, !deploy.isEmpty || release != nil else { return .failure(ToolProblem("Give the job's name and its deploy command.")) }
        let server = text("server").isEmpty ? (defaultServer ?? "") : text("server")
        guard !server.isEmpty else { return .failure(ToolProblem("Say which server: \(servers.joined(separator: ", ")).")) }
        guard servers.contains(server) else { return .failure(ToolProblem("There is no server “\(server)”. The servers: \(servers.joined(separator: ", ")).")) }
        let formatter = ISO8601DateFormatter()
        var date = formatter.date(from: text("at"))
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = formatter.date(from: text("at"))
        }
        var timing: ServerTiming?
        if text("at") == "now", release == nil {
            date = now
            timing = .immediate
        }
        guard let date else { return .failure(ToolProblem("Give the time as ISO 8601 with a time zone, such as 2026-12-15T03:00:00+03:00.")) }
        guard timing == .immediate || date > now else { return .failure(ToolProblem("That time has passed; it is now \(ISO8601DateFormatter().string(from: now)).")) }
        if !text("weekdays").isEmpty || !text("time_zone").isEmpty {
            let parts = text("weekdays").split(separator: ",", omittingEmptySubsequences: false)
            let days = parts.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let weekly = ServerTiming.weekly(days: Set(days), zone: text("time_zone"))
            guard timing == nil, release == nil, days.count == parts.count, weekly.calendarExpression(first: date) != nil else {
                return .failure(ToolProblem("Recurring SSH commands need ISO weekdays 1–7, a time_zone and a matching future first start."))
            }
            timing = weekly
        }
        return .success(ServerJobRequest(name: name, server: server, folder: text("folder").isEmpty ? "~" : text("folder"), runAt: date,
                                         deploy: deploy, check: text("check"), rollback: text("rollback"), preflight: text("preflight"), release: release, timing: timing))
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
