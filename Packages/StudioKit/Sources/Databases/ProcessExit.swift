import Foundation

/// A child process's end, awaited without `waitUntilExit`: off the main thread that spins a run loop which may never
/// hear of the exit, and the task waits forever after the process has gone. The handler is set before the launch,
/// so an exit can't be missed.
public enum ProcessExit {
    /// Launches `process`; the returned function waits for it to end and gives its status.
    public static func launch(_ process: Process) throws -> @Sendable () async -> Int32 {
        // A cancelled caller must still wait. Foundation raises an exception if the
        // termination status is read before the process has actually exited.
        let ended = DispatchGroup()
        ended.enter()
        process.terminationHandler = { _ in ended.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            ended.leave()
            throw error
        }
        return {
            await withCheckedContinuation { continuation in
                ended.notify(queue: .global()) {
                    continuation.resume(returning: process.terminationStatus)
                }
            }
        }
    }
}
