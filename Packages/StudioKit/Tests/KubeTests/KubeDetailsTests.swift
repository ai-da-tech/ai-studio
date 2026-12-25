import Databases
import Kube
import Testing

@Suite struct KubeDetailsTests {
    @Test func podKeepsInitContainersAndSecretReferences() throws {
        let pod = try #require(JSONNode.parse(#"""
        {"metadata":{"name":"api","namespace":"test"},
         "spec":{"initContainers":[{"name":"init","image":"base"}],
                 "containers":[{"name":"api","image":"demo","env":[{"name":"TOKEN","valueFrom":{"secretKeyRef":{"name":"keys","key":"token"}}}]}]},
         "status":{"containerStatuses":[{"name":"api","ready":true,"restartCount":2,"state":{"running":{}}}]}}
        """#))
        let rows = KubeKind.pods.details(of: pod).flatMap { section -> [KubeContainer] in
            if case .containers(let rows) = section { return rows }
            return []
        }
        #expect(rows.map(\.id) == ["init:init", "api"])
        let api = try #require(rows.last)
        #expect(api.ready && api.restarts == 2)
        #expect(api.env.first?.value == "secret keys:token")
    }

    @Test func secretOverviewOnlyListsKeys() throws {
        let obj = try #require(JSONNode.parse(#"{"metadata":{"name":"keys"},"data":{"token":"dGVzdA=="}}"#))
        let sections = KubeKind.secrets.details(of: obj)
        #expect(sections.contains { if case .secret(let keys) = $0 { return keys == ["token"] }; return false })
        #expect(!String(describing: sections).contains("dGVzdA=="))
    }
}
