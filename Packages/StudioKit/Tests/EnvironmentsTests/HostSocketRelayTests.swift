import Foundation
import Testing
@testable import Environments

@Suite struct HostSocketRelayTests {
    /// Programs on the host reach a program here through the relay's socket, each connection its own process.
    @Test func connectionsOnTheHostReachTheirOwnProgramHere() async throws {
        let relay = HostSocketRelay(host: LocalHost(), serve: ProcessLaunch(executable: "/bin/cat", arguments: []))
        let connect = try await relay.start()
        defer { relay.stop() }
        #expect(connect.executable == "python3" && connect.arguments.last == relay.socketPath)
        let mode = try FileManager.default.attributesOfItem(atPath: relay.socketPath)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        func ask(_ text: String) async throws -> String {
            let channel = try ProcessChannel(ProcessLaunch(executable: "/usr/bin/env", arguments: [connect.executable] + connect.arguments))
            defer { channel.close() }
            try channel.send(Data(text.utf8))
            var answer = ""
            for await chunk in channel.incoming {
                answer += String(decoding: chunk, as: UTF8.self)
                if answer.hasSuffix("\n") { break }
            }
            return answer
        }
        async let first = ask("one\n")
        async let second = ask("two\n")
        #expect(try await [first, second] == ["one\n", "two\n"])

        relay.stop()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: relay.socketPath))
    }

    @Test func framesComeOffWhole() {
        var buffer = Data([0, 0, 0, 7, 0, 0, 0, 2, 104, 105, 0, 0, 0, 9, 0, 0])
        let first = HostSocketRelay.frame(from: &buffer)
        #expect(first?.0 == 7 && first?.1 == Data("hi".utf8))
        #expect(HostSocketRelay.frame(from: &buffer) == nil)
        #expect(buffer.count == 6)
    }
}
