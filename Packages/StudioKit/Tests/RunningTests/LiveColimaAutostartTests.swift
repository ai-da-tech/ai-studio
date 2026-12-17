import BuiltinTools
import Foundation
import Synchronization
import Testing
@testable import Running

/// A Run's `docker version` on this Mac with its Colima stopped: the profile its context points at is found, started
/// and waited for, then the command answers. Starts the user's own Colima; run with `STUDIO_COLIMA_LIVE=1` only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_COLIMA_LIVE"] == "1"))
func aRunsDockerCommandStartsTheColimaItNeeds() async throws {
    let steps = [RunConfiguration.Step(command: "docker version --format '{{.Server.Version}}'", folder: NSTemporaryDirectory())]
    let targets = DockerAutostart.targets(for: steps)
    let target = try #require(targets.first, "No Colima profile behind the current docker context.")
    print("target:", target.profile, target.socketPath)
    let wasUp = await DockerPing.answers(at: target.socketPath)
    let log = Mutex("")
    let started = ContinuousClock.now
    let outcome = await ColimaEngines.shared.ensure(target, output: { text in log.withLock { $0 += text } })
    print("outcome:", outcome, "after", ContinuousClock.now - started, "was up:", wasUp)
    print("colima said:\n" + log.withLock { $0 }.suffix(1500))
    #expect(outcome == (wasUp ? .alreadyUp : .started))
    let result = try await ProcessRunner.run("/bin/zsh", ["-lc", steps[0].command], timeout: .seconds(60))
    print("docker:", result.output)
    #expect(result.status == 0)
}
