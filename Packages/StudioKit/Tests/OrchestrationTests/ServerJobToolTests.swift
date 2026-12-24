import AgentKit
import Foundation
import Testing
@testable import Orchestration

@Suite struct ServerJobToolTests {
    private let now = ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z")!
    private let tool = ServerJobTool(servers: ["staging", "prod"], defaultServer: "staging") { request in "Scheduled \(request.name) on \(request.server)." }

    @Test func serverJobsRequireSeparateConsentAndRespectDenials() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let project = UUID()
        for start in ["now", "2026-12-15T03:00:00Z"] {
            let spec = tool.spec(for: .object(["at": .string(start), "name": .string("Check"), "deploy": .string("uptime")]))
            #expect(!spec.canBeGranted)
            #expect(AgentAction.restriction(for: spec, handle: "dev", project: project, defaults: defaults) == .ask)
            defaults.set("deny", forKey: AgentAction.external.key("dev", project: project))
            #expect(AgentAction.restriction(for: spec, handle: "dev", project: project, defaults: defaults) == .deny)
            defaults.removeObject(forKey: AgentAction.external.key("dev", project: project))
        }
    }

    @Test func aJobIsReadFromItsArguments() throws {
        let request = try tool.request(.object([
            "name": .string("Release 2.4"), "at": .string("2026-12-15T03:00:00+03:00"), "deploy": .string(" ./deploy 2.4 "),
            "check": .string("curl -fsS localhost/health"), "rollback": .string("./deploy 2.3"),
            "preflight": .string(" test -x ./deploy "),
        ]), now: now).get()
        #expect(request.server == "staging")
        #expect(request.preflight == "test -x ./deploy")
        #expect(request.folder == "~")
        #expect(request.deploy == "./deploy 2.4")
        #expect(request.runAt == ISO8601DateFormatter().date(from: "2026-12-15T00:00:00Z"))
    }

    @Test func whatIsWrongIsSaid() {
        func problem(_ arguments: [String: JSONValue]) -> String? {
            if case .failure(let problem) = tool.request(.object(arguments), now: now) { problem.message } else { nil }
        }
        #expect(problem(["name": .string("R"), "at": .string("2026-12-15T03:00:00Z")])?.contains("deploy command") == true)
        #expect(problem(["name": .string("R"), "deploy": .string("x"), "at": .string("tonight")])?.contains("ISO 8601") == true)
        #expect(problem(["name": .string("R"), "deploy": .string("x"), "at": .string("2026-12-14T03:00:00Z")])?.contains("has passed") == true)
        #expect(problem(["name": .string("R"), "deploy": .string("x"), "at": .string("2026-12-15T03:00:00Z"), "server": .string("other")])?.contains("no server") == true)
    }

    @Test func releaseCannotAlsoRunShellCommands() throws {
        var args: [String: JSONValue] = ["name": .string("Test"), "at": .string("2026-12-15T03:00:00Z"),
            "release_profile": .string("service-test"), "target_tag": .string("v2"), "previous_tag": .string("v1"),
            "release_project": .string("example/api"), "service": .string("api"), "environment": .string("test")]
        let release = try tool.request(.object(args), now: now).get().release
        #expect(release?.previous == "v1")
        #expect(release?.target == "v2")
        #expect(release?.expectedEnvironment == "test")
        #expect(release?.provider == nil)
        var github = args
        github["release_provider"] = .string("github")
        let parsed = try tool.request(.object(github), now: now).get()
        #expect(parsed.release?.provider == .github)
        github["release_provider"] = .string("unknown")
        #expect(throws: ServerJobTool.ToolProblem.self) { try tool.request(.object(github), now: now).get() }
        var repeatRelease = args
        repeatRelease["weekdays"] = .string("2")
        repeatRelease["time_zone"] = .string("UTC")
        #expect(throws: ServerJobTool.ToolProblem.self) { try tool.request(.object(repeatRelease), now: now).get() }
        for key in ["deploy", "rollback", "check", "preflight", "folder"] {
            args[key] = .string("unsafe")
            #expect(throws: ServerJobTool.ToolProblem.self) { try tool.request(.object(args), now: now).get() }
            args[key] = nil
        }
    }

    @Test func immediateOrWeekly() throws {
        var args: [String: JSONValue] = ["name": .string("Report"), "at": .string("now"), "deploy": .string("true")]
        let once = try tool.request(.object(args), now: now).get()
        #expect(once.runAt == now && once.timing == .immediate)
        args["weekdays"] = .string("2,4")
        args["time_zone"] = .string("Europe/Moscow")
        #expect(throws: ServerJobTool.ToolProblem.self) { try tool.request(.object(args), now: now).get() }
        args["at"] = .string("2026-12-15T03:00:00+03:00")
        let repeated = try tool.request(.object(args), now: now).get()
        #expect(repeated.timing?.calendarExpression(first: repeated.runAt) == "Tue,Thu *-*-* 03:00:00 Europe/Moscow")
        #expect(repeated.timing?.next(after: repeated.runAt, time: repeated.runAt) == repeated.runAt.addingTimeInterval(172800))
        for invalid in ["", "2,8", "1", "2,x"] {
            args["weekdays"] = .string(invalid)
            #expect(throws: ServerJobTool.ToolProblem.self) { try tool.request(.object(args), now: now).get() }
        }
    }

    @Test func everyJobIsAsked() async throws {
        #expect(tool.spec.risk == .external && tool.spec.alwaysAsks)
        let said = try await tool.call(.object(["name": .string("R"), "deploy": .string("x"), "at": .string("2099-01-01T03:00:00Z"), "server": .string("prod")]))
        #expect(said.content == "Scheduled R on prod." && !said.isError)
    }
}

extension ServerJobToolTests {
    @Test func emptyOptionalFieldsAreAsIfLeftOut() throws {
        let request = try tool.request(.object([
            "name": .string("Report"), "at": .string("2026-12-15T03:00:00Z"), "deploy": .string("uptime"),
            "release_provider": .string(""), "release_profile": .string(" "), "weekdays": .string(""), "time_zone": .string("  "),
            "target_tag": .string(""), "folder": .string(""),
        ]), now: now).get()
        #expect(request.release == nil)
        #expect(request.timing == nil)
    }
}
