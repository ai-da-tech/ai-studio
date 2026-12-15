import Foundation
import Testing
@testable import Environments

struct ProcessChannelTests {
    /// Closing a program ends what it started too, even what ignores SIGTERM: a debug adapter's `flutter run`
    /// and the dart servers under it outlived it before.
    @Test func closeEndsTheWholeTree() async throws {
        let channel = try ProcessChannel(ProcessLaunch(
            executable: "/bin/sh",
            arguments: ["-c", #"trap "" TERM; sh -c 'sleep 300' & sleep 300 & echo started; wait"#]
        ))
        for await data in channel.incoming where String(decoding: data, as: UTF8.self).contains("started") { break }
        try await Task.sleep(for: .milliseconds(300))
        // Read once: other tests running beside this one start and end children of this process too.
        let tree = try #require(ProcessTree.children(of: getpid()).lazy.map { ProcessTree.descendants(of: $0) }.first { $0.count >= 2 })
        channel.close()
        try await Task.sleep(for: .seconds(4))
        #expect(tree.allSatisfy { !ProcessTree.isAlive($0) })
    }

    /// A write after close is an error to catch: FileHandle raised an exception there, and a stopped agent's cancel,
    /// sent just after its program was closed, ended the app.
    @Test func writingAfterCloseThrows() throws {
        let channel = try ProcessChannel(ProcessLaunch(executable: "/bin/cat", arguments: []))
        try channel.send(Data("hello\n".utf8))
        channel.close()
        #expect(throws: (any Error).self) { try channel.send(Data("again\n".utf8)) }
        channel.close()
    }
}
