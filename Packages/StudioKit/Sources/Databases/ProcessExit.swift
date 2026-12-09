import Foundation

/// A child process's end, awaited without `waitUntilExit`: off the main thread that spins a run loop which may never
/// hear of the exit, and the task waits forever after the process has gone. The handler is set before the launch,
/// so an exit can't be missed.
public enum ProcessExit {
    /// Launches `process`; the returned function waits for it to end and gives its status.
    public static func launch(_ process: Process) throws -> @Sendable () async -> Int32 {
        let (ended, continuation) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { process in
            continuation.yield(process.terminationStatus)
            continuation.finish()
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.finish()
            throw error
        }
        return {
            for await status in ended { return status }
            return process.terminationStatus
        }
    }
}
