import Foundation
import Testing
@testable import Environments

@Suite struct HostTerminalTests {
    @Test func aLoginShellOnThisMacInTheFolder() throws {
        let launch = try #require(HostTerminal.shell(on: LocalHost(), in: "/tmp"))
        #expect(launch.executable == HostTerminal.loginShell)
        #expect(launch.arguments == ["-l"])
        #expect(launch.directory == "/tmp")
    }

    @Test func theUsersShellOnAnSSHHostWithATerminal() throws {
        let launch = try #require(HostTerminal.shell(on: SSHHost(host: "build"), in: "/srv/my app"))
        #expect(launch.executable == "/usr/bin/ssh")
        #expect(launch.arguments.suffix(4) == ["-t", "build", "--", "cd '/srv/my app' 2>/dev/null; exec \"${SHELL:-/bin/sh}\" -l"])
        #expect(launch.arguments.contains("ControlMaster=auto"))
    }

    @Test func bashInASandboxThroughSbxExec() throws {
        let launch = try #require(HostTerminal.shell(on: SandboxHost(name: "ai-studio-shop"), in: "/Users/me/shop"))
        #expect(launch.arguments == ["exec", "-it", "ai-studio-shop", "sh", "-c", "cd '/Users/me/shop' 2>/dev/null; exec bash -l"])
        #expect(HostTerminal.sandbox("x").arguments == ["exec", "-it", "x", "bash", "-l"])
    }
}
