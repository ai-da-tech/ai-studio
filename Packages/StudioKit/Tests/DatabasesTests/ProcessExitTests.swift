import Foundation
import Testing
import Databases

@Test func cancelledWaitStillReturnsProcessExitStatus() async throws {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", "read line; exit 17"]
    let input = Pipe()
    process.standardInput = input
    let ended = try ProcessExit.launch(process)
    let waiter = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await ended()
    }
    try? await Task.sleep(for: .milliseconds(100))
    try input.fileHandleForWriting.close()
    #expect(await waiter.value == 17)
    #expect(await ended() == 17)
}
