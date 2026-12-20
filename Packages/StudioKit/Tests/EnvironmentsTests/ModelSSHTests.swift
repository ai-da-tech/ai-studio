import Foundation
@testable import Environments
import Testing

@Suite struct ModelSSHTests {
    @Test func strictLoopbackForwarding() throws {
        let ssh = try ModelSSH(SSHHost(host: "example.invalid"))
        let args = try ssh.arguments(local: 18080, remote: 8080, start: nil)
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(!args.contains("StrictHostKeyChecking=accept-new"))
        #expect(args.contains("ExitOnForwardFailure=yes"))
        #expect(args.contains("127.0.0.1:18080:127.0.0.1:8080"))
        #expect(args.contains("-N"))
        let managed = try ssh.arguments(local: 18080, remote: 8080, start: Data("model path".utf8))
        #expect(managed.contains("-tt"))
        #expect(managed.last?.contains("model path") == false)
        #expect(throws: URLError.self) { try ssh.arguments(local: 0, remote: 8080, start: nil) }
        #expect(throws: CocoaError.self) { try ModelSSH(SSHHost(host: "-invalid")) }
    }
}
