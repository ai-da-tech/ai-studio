import Foundation
import Testing

@testable import Environments

@Suite struct ChildProcessStoppingTests {
    @Test func endOfOutputIsNotAwaitedWhileAGrandchildHoldsThePipe() async throws {
        let command = RunningCommand(executable: "/bin/sh", arguments: ["-c", "echo hi; (sleep 20 &) ; exit 3"])
        let started = ContinuousClock.now
        var events: [RunEvent] = []
        for await event in command.events { events.append(event) }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(events.contains(.exited(3)))
        #expect(events.contains(.output("hi\n")))
    }

    @Test func stopKillsGroupMembersThatIgnoreTermEvenAfterTheLeaderExited() async throws {
        let command = RunningCommand(
            executable: "/bin/sh",
            arguments: ["-c", "(trap '' TERM; echo $$; while :; do sleep 1; done) & echo child=$!; sleep 30"])
        var childPID: pid_t?
        for await event in command.events {
            if case .output(let text) = event, let range = text.range(of: "child=") {
                childPID = pid_t(text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n")[0])
                break
            }
        }
        let child = try #require(childPID)
        command.stop()
        try await Task.sleep(for: .seconds(3.5))
        #expect(!ProcessTree.isAlive(child))
    }

    @Test func closeEndsTheProgramWhileAWriteIsStuck() async throws {
        let channel = try ProcessChannel(ProcessLaunch(executable: "/bin/sh", arguments: ["-c", "sleep 30"]))
        let write = Task.detached { try? channel.send(Data(count: 8_000_000)) }
        try await Task.sleep(for: .milliseconds(500))
        let started = ContinuousClock.now
        channel.close()
        #expect(ContinuousClock.now - started < .seconds(1))
        _ = await write.value
    }
}
