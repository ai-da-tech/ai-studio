@testable import Environments
import Foundation
import Testing

@Suite struct GoPrivateModulesTests {
    @Test func privatePatternsAreCacheFolders() {
        #expect(GoPrivateModules.cacheFolders(for: "gitlab.example.com/*,example.org/Team/repo, *.corp.example,notahost")
                == ["gitlab.example.com", "example.org/!team/repo"])
    }

    @Test func goInsideTriesTheCopiedModulesFirst() {
        let script = GoPrivateModules.settings(proxy: "/home/agent/.cache/ai-studio/goproxy", patterns: ["gitlab.example.com/*"])
        #expect(script == "go env -w GOPROXY='file:///home/agent/.cache/ai-studio/goproxy,https://proxy.golang.org,direct' GONOSUMDB='gitlab.example.com/*' GONOPROXY= GOPRIVATE=")
    }

    @Test func aRepositoryIgnoringVSCodeStillHasItsLaunchJSON() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: ".vscode"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: root.appending(path: ".vscode/launch.json"))
        // This Mac's own folder already has it: nothing to copy.
        let copied = await WorkspaceSettings.bring([root.path(percentEncoded: false)], to: LocalHost())
        #expect(copied.isEmpty)
    }
}
