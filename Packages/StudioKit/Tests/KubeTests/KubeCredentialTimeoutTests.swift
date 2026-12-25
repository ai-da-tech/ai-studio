import Darwin
import Foundation
import Testing
@testable import Kube

struct KubeCredentialTimeoutTests {
    /// A credential command that doesn't answer — waiting for a sign-in or a VPN — ends after its limit with a
    /// failure that says so, instead of keeping the cluster connecting for good.
    @Test func aSilentCommandTimesOut() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let command = ["/bin/sh", "-c", #"echo $$ > "$1"; exec /bin/sleep 30"#, "credential", pidFile.path]
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await KubeConfig.run(command, environment: ProcessInfo.processInfo.environment, limit: .seconds(1))
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        let recorded = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(pid_t(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = kill(pid, 0) == -1 && errno == ESRCH
        #expect(gone, "the command was left running")
    }
}
