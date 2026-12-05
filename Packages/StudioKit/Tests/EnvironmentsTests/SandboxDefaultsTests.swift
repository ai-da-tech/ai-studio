import Foundation
import Testing
@testable import Environments

@Suite struct SandboxDefaultsTests {
    @Test func defaultsBecomeSbxAndContainerFlags() {
        let defaults = SandboxDefaults(cpus: 6, memoryGiB: 12, allowedHosts: ["api.example.com"], deniedHosts: ["*.ads.net", "tracker.io"],
                                       environment: ["GOFLAGS=-mod=mod", "TZ", "1BAD=x", "bad name=x"])
        #expect(defaults.sandboxArguments == ["--cpus", "6", "--memory", "12g", "--deny-network", "*.ads.net", "--deny-network", "tracker.io",
                                              "-e", "GOFLAGS=-mod=mod", "-e", "TZ"])
        #expect(defaults.containerArguments == ["--cpus", "6", "--memory", "12G", "--env", "GOFLAGS=-mod=mod", "--env", "TZ"])
        #expect(SandboxDefaults().sandboxArguments.isEmpty)
        #expect(SandboxDefaults().containerArguments == ["--cpus", "4", "--memory", "8G"])
        #expect(SandboxDefaults.lines(" a.io \n\n b.io, a.io ") == ["a.io", "b.io"])
    }
}
