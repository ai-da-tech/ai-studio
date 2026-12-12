import AppKit
import Environments
import Foundation
@testable import Terminals
import Testing

@Suite struct TerminalEnvironmentTests {
    @Test func theShellGetsThisMacsPathUnlessTheLaunchHasOne() {
        let inherited = ["PATH": "/usr/bin:/bin", "SSH_AUTH_SOCK": "/tmp/agent", "TMPDIR": "/tmp/x/", "HOME": "/Users/me", "SECRET_TOKEN": "t"]
        let plain = TerminalSession.environment(for: ProcessLaunch(executable: "/bin/zsh", arguments: ["-l"]), inherited: inherited)
        #expect(plain == ["TERM_PROGRAM=AIStudio", "PATH=/usr/bin:/bin", "SSH_AUTH_SOCK=/tmp/agent", "TMPDIR=/tmp/x/"],
                "only what a shell needs is passed on, not the rest of AI Studio's environment")

        let own = TerminalSession.environment(for: ProcessLaunch(executable: "/usr/bin/ssh", arguments: ["host"], environment: ["PATH": "/opt/bin", "B": "2", "A": "1"]), inherited: inherited)
        #expect(own == ["TERM_PROGRAM=AIStudio", "SSH_AUTH_SOCK=/tmp/agent", "TMPDIR=/tmp/x/", "A=1", "B=2", "PATH=/opt/bin"])
    }

    @Test func aLoginShellIsNamedWithADash() {
        #expect(TerminalSession.execName(for: ProcessLaunch(executable: "/bin/zsh", arguments: ["-l"])) == "-zsh")
        #expect(TerminalSession.execName(for: ProcessLaunch(executable: "/usr/bin/ssh", arguments: ["-t", "host"])) == nil)
    }

    @Test func wrappedRowsAreJoined() {
        // Four columns: "abcd" filled its row and went on in the next; "ef" ended its line.
        #expect(TerminalSession.joined("abcd\nef\ngh", columns: 4) == "abcdef\ngh\n")
        #expect(TerminalSession.joined("abcd\nef", columns: 0) == "abcd\nef\n", "before it is laid out, every row is a line")
    }
}

/// A real shell in a pseudo-terminal, as a project's Terminal tab runs it.
@MainActor
@Suite(.serialized) struct LiveTerminalTests {
    init() { _ = NSApplication.shared }

    @Test func aShellRunsAndItsEndIsSeen() async throws {
        let session = TerminalSession(name: "sh", launch: ProcessLaunch(executable: "/bin/sh", arguments: []))
        _ = session.view
        #expect(session.isRunning && session.displayTitle == "sh")
        session.send("echo terminal-$((40 + 2)); exit 3\n")
        for _ in 0..<100 where session.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.state == .ended(3))
        #expect(session.screenText().contains("terminal-42"))
        #expect(session.screenText().contains("The shell ended."))
    }

    @Test func aStreamTerminalSendsWhatIsTypedUntilItEnds() async throws {
        let typed = Typed()
        let session = StreamTerminalSession(name: "pod", write: { await typed.add($0) }, resize: { _, _ in })
        session.receive(Data("pod$ ".utf8))
        session.view.send(txt: "ls\r")
        for _ in 0..<40 where await typed.text.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(await typed.text == "ls\r")
        session.end("The connection closed.")
        session.end("Something else")
        #expect(session.ended == "The connection closed.", "the first reason stays")
        session.view.send(txt: "pwd\r")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await typed.text == "ls\r", "nothing goes to a stream that ended")
    }
}

private actor Typed {
    var text = ""
    func add(_ data: Data) { text += String(decoding: data, as: UTF8.self) }
}
