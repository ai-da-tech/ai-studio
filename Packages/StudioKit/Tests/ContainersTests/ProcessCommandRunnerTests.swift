import Foundation
import Testing
@testable import Containers

@Suite struct ProcessCommandRunnerTests {
    /// A page that goes away cancels its `docker` before it starts: nothing is launched and nothing is interrupted —
    /// interrupting a process not launched yet throws an Objective-C exception, which ended the app.
    @Test func aRunCancelledBeforeItStartsThrowsInsteadOfInterrupting() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessCommandRunner().run(URL(filePath: "/bin/sleep"), ["5"], environment: [:], line: nil)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    /// Cancelled while it runs, the program is interrupted and its status comes back.
    @Test func aRunningProgramIsInterruptedWhenCancelled() async throws {
        let task = Task { try await ProcessCommandRunner().run(URL(filePath: "/bin/sleep"), ["30"], environment: [:], line: nil) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = try await task.value
        #expect(result.status != 0)
    }

    @Test func outputAndStatusComeBack() async throws {
        let result = try await ProcessCommandRunner().run(URL(filePath: "/bin/echo"), ["hello"], environment: [:], line: nil)
        #expect(result.status == 0)
        #expect(result.output.contains("hello"))
    }
}
