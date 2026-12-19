import Foundation
import Kube
import Testing

/// lime's ~/.kube/config on 2026-12-15: an old context and preprod-3 on one API server, a production one, and the
/// test cluster just imported.
private let shared = #"""
{"kind":"Config",
 "clusters":[{"name":"k8s-preprod","cluster":{"server":"https://10.191.76.4:6443"}},
             {"name":"k8s-prod-2","cluster":{"server":"https://10.191.10.20:6443"}},
             {"name":"k8s-preprod-3","cluster":{"server":"https://10.191.76.4:6443/"}},
             {"name":"lime-test-k2","cluster":{"server":"https://10.191.50.4:6443"}}],
 "users":[{"name":"u","user":{"token":"t"}}],
 "contexts":[{"name":"kubernetes-k2-managed-k8s-preprod","context":{"cluster":"k8s-preprod","user":"u"}},
             {"name":"kubernetes-k2-managed-k8s-prod","context":{"cluster":"k8s-prod-2","user":"u"}},
             {"name":"kubernetes-k2-managed-k8s-preprod-3","context":{"cluster":"k8s-preprod-3","user":"u"}},
             {"name":"lime-test-k2","context":{"cluster":"lime-test-k2","user":"u"}}]}
"""#

private func names(_ chosen: [[KubeContext]]) -> [[String]] { chosen.map { $0.map(\.name) } }

@Test func aServerWithNoListLeavesOutWhatAnotherShows() throws {
    let contexts = try KubeConfig.parse(Data(shared.utf8)).contexts
    let preprod = KubeClusterChoice.Server(allowed: ["kubernetes-k2-managed-k8s-preprod-3"], contexts: contexts)
    let test = KubeClusterChoice.Server(allowed: [], contexts: contexts)
    // The old context is preprod-3's API server under another name: shown once, by the server that lists it.
    #expect(names(KubeClusterChoice.choose([preprod, test])) == [["kubernetes-k2-managed-k8s-preprod-3"], ["kubernetes-k2-managed-k8s-prod", "lime-test-k2"]])
    // The same with the server with no list first.
    #expect(names(KubeClusterChoice.choose([test, preprod])) == [["kubernetes-k2-managed-k8s-prod", "lime-test-k2"], ["kubernetes-k2-managed-k8s-preprod-3"]])
}

@Test func serversWithListsShowWhatTheyList() throws {
    let contexts = try KubeConfig.parse(Data(shared.utf8)).contexts
    let one = KubeClusterChoice.Server(allowed: ["lime-test-k2", "missing"], contexts: contexts)
    let other = KubeClusterChoice.Server(allowed: ["kubernetes-k2-managed-k8s-preprod", "lime-test-k2"], contexts: contexts)
    // Listed by name, so both contexts on one API server stay; a context listed twice goes to the first server.
    #expect(names(KubeClusterChoice.choose([one, other])) == [["lime-test-k2"], ["kubernetes-k2-managed-k8s-preprod"]])
}

/// Production too: it opens read only, as every cluster does (the user, 2026-12-15: "why needless restrictions?").
@Test func aLoneServerWithNoListShowsEveryClusterOnce() throws {
    let contexts = try KubeConfig.parse(Data(shared.utf8)).contexts
    let all = KubeClusterChoice.Server(allowed: [], contexts: contexts)
    // preprod and preprod-3 are one API server: it shows once, under the first context of the file.
    #expect(names(KubeClusterChoice.choose([all])) == [["kubernetes-k2-managed-k8s-preprod", "kubernetes-k2-managed-k8s-prod", "lime-test-k2"]])
    // A second server with no list on the same file shows nothing more.
    #expect(names(KubeClusterChoice.choose([all, all])) == [["kubernetes-k2-managed-k8s-preprod", "kubernetes-k2-managed-k8s-prod", "lime-test-k2"], []])
}

@Test func identicalContextNamesOnDifferentEndpointsRemainAccessible() throws {
    let name = "lime-test-k2"
    let first = try KubeConfig.parse(Data(shared.utf8)).contexts.filter { $0.name == name }
    let second = try KubeConfig.parse(Data(shared.replacingOccurrences(of: "10.191.50.4", with: "10.191.50.5").utf8)).contexts.filter { $0.name == name }
    for a in [[], [name]] {
        for b in [[], [name]] {
            let servers = [KubeClusterChoice.Server(allowed: a, contexts: first), .init(allowed: b, contexts: second)]
            #expect(names(KubeClusterChoice.choose(servers)) == [[name], [name]])
        }
    }
}
