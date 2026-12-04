import Foundation
import Testing
@testable import Environments

@Suite struct SandboxManagerTests {
    @Test func readsSandboxesWithTheirSizesAndTheDisk() {
        let list = """
        [{"name":"ai-studio-shop-1a2b3c","id":"7d8b","agent":"shell","status":"running","last_used_at":"2026-12-03T18:17:42.99288Z",
          "workspaces":["/Users/me/shop"],"created_at":"2026-12-02T18:54:01Z"},
         {"name":"sbx-kit-builder","agent":"sbx-kit-builder","status":"stopped","cpus":4,"memory_mib":8192,"detached":true}]
        """
        let disk = """
        {"containers":[{"name":"ai-studio-shop-1a2b3c","size":726847488,"state":"running"}],
         "images":[{"id":"sha256:aaa","names":["docker.io/library/sandbox-kit-assembled:01ce"],"unique_size":421311088,"size":3020708731,"containers":0},
                   {"id":"sha256:bbb","names":[],"unique_size":5,"size":9,"containers":1}],
         "summaries":[{"type":"Images","total_count":89,"active":3,"size":33820000000,"reclaimable":28570000000}],
         "volumes":[]}
        """
        let overview = SandboxManager.parse(list: Data(list.utf8), disk: Data(disk.utf8))
        #expect(overview.sandboxes.map(\.name) == ["ai-studio-shop-1a2b3c", "sbx-kit-builder"])
        let shop = overview.sandboxes[0]
        #expect(shop.isRunning && !shop.isBuilder && shop.size == 726847488 && shop.workspaces == ["/Users/me/shop"])
        #expect(shop.lastUsedAt != nil && shop.createdAt != nil)
        #expect(overview.sandboxes[1].isBuilder && overview.sandboxes[1].memoryMiB == 8192 && overview.sandboxes[1].size == nil)
        #expect(overview.usage == [SandboxManager.Usage(type: "Images", count: 89, active: 3, size: 33820000000, reclaimable: 28570000000)])
        #expect(overview.images.map(\.title) == ["sandbox-kit-assembled:01ce", "bbb"])
        #expect(overview.images.map(\.isUnused) == [true, false])
        // Without disk figures the list still reads.
        #expect(SandboxManager.parse(list: Data(list.utf8), disk: Data("{}".utf8)).sandboxes.count == 2)
    }

    @Test func readsDetailsPruningAndTheBuildersCache() {
        let details = SandboxManager.parseDetails(Data("""
        {"name":"x","kits":["docker.io/sbx/shell@sha256:58","/kits/java"],"image":"sandbox-kit-assembled:44d9","network_policy":{"scope":"global"},"sessions":0,"created_version":"v0.54.0"}
        """.utf8))
        #expect(details == SandboxManager.Details(kits: ["docker.io/sbx/shell@sha256:58", "/kits/java"], image: "sandbox-kit-assembled:44d9",
                                                  network: "global", sessions: 0, version: "v0.54.0"))
        #expect(SandboxManager.parsePrunable(Data(#"{"would_remove":[{"name":"a","agent":"shell"},{"name":"b"}]}"#.utf8)) == ["a", "b"])
        let builder = """
        {"Active":"1","Reclaimable":"137.9MB (27%)","Size":"495.4MB","TotalCount":"3","Type":"Images"}
        {"Active":"0","Reclaimable":"7.763GB","Size":"7.77GB","TotalCount":"50","Type":"Build Cache"}
        """
        #expect(SandboxManager.parseBuilderCache(builder) == "7.77GB")
    }
}
