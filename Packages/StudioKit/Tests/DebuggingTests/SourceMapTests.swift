import AgentKit
import Foundation
@testable import Debugging
import Testing

@Suite struct SourceMapTests {
    static let arguments: JSONValue = .object(["sourceFileMap": .object([
        "/src": .string("/Users/me/svc/"),
        "/src/lib": .string("/Users/me/shared"),
    ])])

    /// netcoredbg takes breakpoints by the path in the PDBs and gives frames by it.
    @Test func netcoredbgsPathsAreTheBuildsBothWays() {
        let map = SourceMap(Self.arguments, type: "coreclr")
        #expect(map.remote("/Users/me/svc/Program.cs") == "/src/Program.cs")
        #expect(map.remote("/Users/me/shared/Util.cs") == "/src/lib/Util.cs")
        #expect(map.local("/src/Program.cs") == "/Users/me/svc/Program.cs")
        #expect(map.local("/src/lib/Util.cs") == "/Users/me/shared/Util.cs", "the longer build path wins")
        // Only whole folders: /srcx isn't under /src.
        #expect(map.local("/srcx/A.cs") == "/srcx/A.cs" && map.remote("/Users/me/svcx/A.cs") == "/Users/me/svcx/A.cs")
        // A program built at the root.
        let root = SourceMap(.object(["sourceFileMap": .object(["/": .string("/Users/me/svc")])]), type: "coreclr")
        #expect(root.remote("/Users/me/svc/Program.cs") == "/Program.cs")
        #expect(root.local("/Program.cs") == "/Users/me/svc/Program.cs")
    }

    /// `${workspaceFolder}` may be `/tmp/…`, while a project on this Mac gives its breakpoints by the real path.
    @Test func aLinkedFolderMapsByEitherPath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sourcemap-\(UUID().uuidString)").path
        let link = folder + "-link"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
        defer { try? FileManager.default.removeItem(atPath: link); try? FileManager.default.removeItem(atPath: folder) }
        let real = try #require(realPath(folder))
        let map = SourceMap(.object(["sourceFileMap": .object(["/src": .string(link)])]), type: "coreclr")
        #expect(map.remote(real + "/Program.cs") == "/src/Program.cs")
        #expect(map.remote(link + "/Program.cs") == "/src/Program.cs")
        #expect(map.local("/src/Program.cs") == real + "/Program.cs", "frames come by the path the editor's breakpoints have")
    }

    private func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func adaptersThatMapThemselvesAreLeftAlone() {
        #expect(SourceMap(Self.arguments, type: "go").isEmpty)
        #expect(SourceMap(.object([:]), type: "coreclr").isEmpty)
        #expect(SourceMap(.object([:]), type: "coreclr").remote("/a/b.cs") == "/a/b.cs")
    }
}
