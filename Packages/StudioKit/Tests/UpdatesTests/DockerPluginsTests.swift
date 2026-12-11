import Foundation
@testable import Updates
import Testing

@Suite struct DockerPluginsTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aLinkDockerDesktopLeftBehindIsReplacedAndAWorkingPluginKept() throws {
        let plugins = try folder()
        let tools = try folder()
        defer { try? FileManager.default.removeItem(at: plugins); try? FileManager.default.removeItem(at: tools) }
        let ours = tools.appending(path: "docker-compose")
        try Data("#!/bin/sh\n".utf8).write(to: ours)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ours.path)
        // Docker Desktop's link to an app that is gone.
        try FileManager.default.createSymbolicLink(atPath: plugins.appending(path: "docker-compose").path, withDestinationPath: "/Applications/Gone.app/docker-compose")
        #expect(DockerPlugins.found(.compose, userFolder: plugins, systemFolders: []) == nil)
        try DockerPlugins.link(ours, as: .compose, in: plugins)
        #expect(DockerPlugins.found(.compose, userFolder: plugins, systemFolders: []) != nil)
        // Now it works: linking again would replace it, so it refuses.
        #expect(throws: UpdateError.self) { try DockerPlugins.link(ours, as: .compose, in: plugins) }
    }

    @Test func aPackagesPluginCounts() throws {
        let plugins = try folder()
        let homebrew = try folder()
        defer { try? FileManager.default.removeItem(at: plugins); try? FileManager.default.removeItem(at: homebrew) }
        let buildx = homebrew.appending(path: "docker-buildx")
        try Data("#!/bin/sh\n".utf8).write(to: buildx)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: buildx.path)
        #expect(DockerPlugins.found(.buildx, userFolder: plugins, systemFolders: [homebrew.path]) == buildx)
    }

    @Test func aRunNeedsThePluginsItsCommandsUse() {
        #expect(DockerPlugins.needed(by: "docker compose -f x up") == [.compose])
        #expect(DockerPlugins.needed(by: "docker build -t a . && docker run a") == [.buildx])
        #expect(DockerPlugins.needed(by: "go run .").isEmpty)
        #expect(DockerPlugins.compose().assetName("v5.8.1") == "docker-compose-darwin-aarch64")
    }
}
