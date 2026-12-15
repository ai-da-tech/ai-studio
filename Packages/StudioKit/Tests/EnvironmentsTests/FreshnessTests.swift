import Testing
import Environments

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
    #expect(ContainerHost(name: "a").identity != SandboxHost(name: "a").identity)
}
