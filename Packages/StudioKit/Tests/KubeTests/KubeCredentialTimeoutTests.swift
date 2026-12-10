import Foundation
import Testing
@testable import Kube

struct KubeCredentialTimeoutTests {
    /// A credential command that doesn't answer — waiting for a sign-in or a VPN — ends after its limit with a
    /// failure that says so, instead of keeping the cluster connecting for good.
    @Test func aSilentCommandTimesOut() async throws {
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await KubeConfig.run(["sleep", "30"], environment: ProcessInfo.processInfo.environment, limit: .seconds(1))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        let left = Process()
        left.executableURL = URL(filePath: "/usr/bin/pgrep")
        left.arguments = ["-f", "^sleep 30$"]
        left.standardOutput = FileHandle.nullDevice
        try left.run()
        left.waitUntilExit()
        #expect(left.terminationStatus != 0, "the command was left running")
    }
}
