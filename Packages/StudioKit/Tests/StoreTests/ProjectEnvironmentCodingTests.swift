import Foundation
@testable import Store
import Testing

/// Environments are stored as Swift wrote them before the hand-written coding: other projects' rows keep reading.
@Test func projectEnvironmentKeepsItsStoredForm() throws {
    let cases: [(ProjectEnvironment, String)] = [
        (.local, #"{"local":{}}"#),
        (.sandbox(kit: "go"), #"{"sandbox":{"kit":"go"}}"#),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for (environment, json) in cases {
        #expect(String(decoding: try encoder.encode(environment), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(ProjectEnvironment.self, from: Data(json.utf8)) == environment)
    }
    let ssh = ProjectEnvironment.ssh(host: "box", login: nil)
    #expect(try JSONDecoder().decode(ProjectEnvironment.self, from: try encoder.encode(ssh)) == ssh)
}

/// An Apple container, which AI Studio no longer offers (2026-12-16), opens as a Docker Sandbox.
@Test func appleContainerProjectReadsAsSandbox() throws {
    let stored = #"{"container":{"image":"ai-studio"}}"#
    #expect(try JSONDecoder().decode(ProjectEnvironment.self, from: Data(stored.utf8)) == .sandbox(kit: ""))
}
