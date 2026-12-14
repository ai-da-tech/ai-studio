import AgentKit
import Foundation
import Testing
@testable import Orchestration

@Suite struct ServerJobToolTests {
    private let now = ISO8601DateFormatter().date(from: "2026-12-14T12:00:00Z")!
    private let tool = ServerJobTool(servers: ["staging", "prod"], defaultServer: "staging") { request in "Scheduled \(request.name) on \(request.server)." }

    @Test func aJobIsReadFromItsArguments() throws {
        let request = try tool.request(.object([
            "name": .string("Release 2.4"), "at": .string("2026-12-15T03:00:00+03:00"), "deploy": .string(" ./deploy 2.4 "),
            "check": .string("curl -fsS localhost/health"), "rollback": .string("./deploy 2.3"),
        ]), now: now).get()
        #expect(request.server == "staging")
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

    @Test func everyJobIsAsked() async throws {
        #expect(tool.spec.risk == .external && tool.spec.alwaysAsks)
        let said = try await tool.call(.object(["name": .string("R"), "deploy": .string("x"), "at": .string("2099-01-01T03:00:00Z"), "server": .string("prod")]))
        #expect(said.content == "Scheduled R on prod." && !said.isError)
    }
}
