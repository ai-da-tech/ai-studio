@testable import Environments
import Foundation
import Testing

/// sbx's JSON as v0.54 prints it.
@Suite struct SandboxNetworkTests {
    @Test func rulesSayWhoseTheyAreAndWhatTheyDecide() throws {
        let json = """
        {"rules": [
          {"id": "default-ai-services", "name": "default-ai-services", "scope": "global", "resource_type": "network", "decision": "allow",
           "resources": ["api.anthropic.com:443", "**.openai.com:443"], "editable": true, "provenance": {"created_via": "default"}},
          {"id": "default-fs-read-allow-all", "scope": "global", "resource_type": "filesystem", "decision": "allow", "resources": ["**"]},
          {"id": "a4445e60", "name": "a4445e60", "scope": "sandbox:probe", "resource_type": "network", "decision": "allow",
           "resources": ["neverssl.com:80"], "editable": true, "provenance": {"created_via": "approval"}},
          {"id": "default-deny-all", "scope": "global", "resource_type": "network", "decision": "deny", "resources": ["**"], "editable": false}
        ]}
        """
        let rules = try SandboxNetwork.parseRules(Data(json.utf8))
        #expect(rules.map(\.id) == ["default-ai-services", "a4445e60", "default-deny-all"])
        #expect(rules[1].isSandboxOwn && rules[1].createdVia == "approval" && rules[1].decision == .allow)
        #expect(!rules[0].isSandboxOwn && rules[2].decision == .deny && !rules[2].isEditable)
    }

    @Test func requestsComeBlockedOrAllowedLatestFirst() throws {
        let json = """
        {"allowed": [{"sandbox_id": "probe", "host": "pypi.org:443", "proxy_type": "forward-bypass", "count": 1,
                      "first_seen": "2026-12-01T10:59:25.130926+03:00", "last_seen": "2026-12-01T10:59:25.130926+03:00"}],
         "blocked": [{"sandbox_id": "probe", "host": "example.com:443", "proxy_type": "forward",
                      "rule": "no applicable policies", "reason": "No matching allow rule (default deny)", "count": 2,
                      "first_seen": "2026-12-01T10:59:54.959151+03:00", "last_seen": "2026-12-01T10:59:55.009943+03:00"}]}
        """
        let requests = try SandboxNetwork.parseRequests(Data(json.utf8))
        #expect(requests.map(\.host) == ["example.com:443", "pypi.org:443"])
        #expect(!requests[0].isAllowed && requests[0].count == 2 && requests[0].reason == "No matching allow rule (default deny)")
        #expect(requests[1].isAllowed && requests[1].lastSeen != nil)
    }

    @Test func onlyThisSandboxsApprovalsAreTaken() throws {
        let json = """
        [{"created_at": "2026-12-01T10:59:54.958995+03:00", "detail": "Protocol: TCP", "id": "network:39ux",
          "options": [{"id": "allow", "label": "Allow"}, {"id": "dismiss", "label": "Dismiss"}], "sandbox_name": "probe", "title": "example.com:443"},
         {"created_at": "2026-12-01T10:59:55.021008+03:00", "id": "network:bV18", "options": [], "sandbox_name": "other", "title": "neverssl.com:80"}]
        """
        let approvals = try SandboxNetwork.parseApprovals(Data(json.utf8), sandbox: "probe")
        #expect(approvals.count == 1)
        #expect(approvals[0].host == "example.com:443" && approvals[0].options.map(\.id) == ["allow", "dismiss"])
    }

    /// Against a real sandbox, when `STUDIO_SBX_NETWORK` names one: a rule added, seen, and taken away.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_SBX_NETWORK"] != nil))
    func aSandboxsRulesChangeInSbx() async throws {
        let sandbox = ProcessInfo.processInfo.environment["STUDIO_SBX_NETWORK"]!
        let host = "studio-test-\(UUID().uuidString.prefix(8).lowercased()).example.com"
        try await SandboxNetwork.add(.deny, [host], to: sandbox)
        let added = try #require(try await SandboxNetwork.rules(of: sandbox).first { $0.resources.contains(host) })
        #expect(added.isSandboxOwn && added.decision == .deny)
        try await SandboxNetwork.remove(added, from: sandbox)
        #expect(try await SandboxNetwork.rules(of: sandbox).contains { $0.resources.contains(host) } == false)
        _ = try await SandboxNetwork.requests(of: sandbox)
        _ = try await SandboxNetwork.approvals(of: sandbox)
    }
}
