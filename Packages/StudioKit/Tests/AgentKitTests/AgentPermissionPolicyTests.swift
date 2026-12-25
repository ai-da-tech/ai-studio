import AgentKit
import Foundation
import Testing

@Suite struct AgentPermissionPolicyTests {
    @Test func restrictionsOverrideGrantsAndUnattendedWork() throws {
        let spec = ToolSpec(name: "edit_file", description: "", risk: .write)
        let call = ToolCall(id: "1", name: spec.name, arguments: .object([:]))
        #expect(AgentPermissionPolicy.verdict(mode: .plan, call: call, spec: spec, granted: true) == .refuse(AgentMode.planRefusal))
        #expect(AgentPermissionPolicy.restriction(.ask, mode: .auto, call: call, spec: spec, unattended: false) == .ask)
        for rule in [AgentAction.Rule.ask, .deny] {
            guard case .refuse = AgentPermissionPolicy.restriction(rule, mode: .auto, call: call, spec: spec, unattended: true)
            else { Issue.record("Expected an unattended refusal"); continue }
        }
        #expect(AgentPermissionPolicy.risk(ofACPKind: nil) == .external)
        #expect(AgentPermissionPolicy.risk(ofACPKind: "edit") == .write)
        #expect(AgentPermissionPolicy.risk(ofACPKind: "search") == .read)
    }

    @Test func persistentGrantsAreScopedAndRevocable() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        for always in [true, false] {
            let spec = ToolSpec(name: "tool", description: "", risk: .external, alwaysAsks: always)
            #expect(AgentPermissionPolicy.resolve(.forAgent, spec: spec, requester: "a", defaults: defaults) == .allow)
            #expect(AgentGrants.tools(for: "a", defaults: defaults).contains("tool") == !always)
            #expect(AgentGrants.tools(for: "b", defaults: defaults).isEmpty)
        }
        AgentGrants.revoke("tool", for: "a", defaults: defaults)
        #expect(AgentGrants.tools(for: "a", defaults: defaults).isEmpty)
    }
}
