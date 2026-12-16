import Testing
import Environments
import Store

@Test func onlyTheNewestReadIsShown() {
    var reads = Freshness()
    let first = reads.begin()
    let second = reads.begin()
    #expect(!reads.isLatest(first) && reads.isLatest(second))
    reads.invalidate()
    #expect(!reads.isLatest(second))
}

@Test func hostsSayWhichPlaceTheyAre() {
    #expect(LocalHost().identity == "local")
    #expect(SandboxHost(name: "a").identity != SandboxHost(name: "b").identity)
    #expect(SandboxHost(name: "a").identity != LocalHost().identity)
}

@Test func sshHostsDifferByUserAndPortAndStayTheSame() {
    let a = SSHHost(host: "h", login: SSHLogin(user: "u", port: 22))
    #expect(a.identity == SSHHost(host: "h", login: SSHLogin(user: "u", port: 22)).identity)
    #expect(a.identity != SSHHost(host: "h", login: SSHLogin(user: "v", port: 22)).identity)
    #expect(a.identity != SSHHost(host: "h", login: SSHLogin(user: "u", port: 2222)).identity)
    #expect(a.identity != SSHHost(host: "g", login: SSHLogin(user: "u", port: 22)).identity)
    #expect(a.identity != LocalHost().identity)
}
