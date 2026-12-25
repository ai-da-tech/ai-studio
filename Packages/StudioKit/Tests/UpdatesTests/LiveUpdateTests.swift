import Foundation
import Testing
@testable import Updates

/// The whole update on real builds, when `STUDIO_UPDATE_E2E` names a folder with `installed/AIStudio.app` (the
/// older version) and `release/AIStudio-<v>.zip` with its `.sha256`, both signed with one certificate
/// (scripts/release.sh). The same fixture works for AIStudioCode. The swapped-in app isn't opened.
@Suite struct LiveUpdateTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_UPDATE_E2E"] != nil))
    func anOlderCopyIsReplacedByTheRelease() async throws {
        let root = URL(filePath: ProcessInfo.processInfo.environment["STUDIO_UPDATE_E2E"]!)
        let product = FileManager.default.fileExists(atPath: root.appending(path: "installed/AIStudio Code.app").path)
            ? "AIStudioCode" : "AIStudio"
        let installed = root.appending(path: product == "AIStudioCode" ? "installed/AIStudio Code.app" : "installed/AIStudio.app")
        let releaseFolder = root.appending(path: "release")
        let zip = try #require(try FileManager.default.contentsOfDirectory(at: releaseFolder, includingPropertiesForKeys: nil).first { $0.pathExtension == "zip" && $0.lastPathComponent.hasPrefix(product + "-") })
        let version = try #require(AppVersion(String(zip.deletingPathExtension().lastPathComponent.dropFirst(product.count + 1))))
        let files = ["/assets/1": try Data(contentsOf: zip), "/assets/2": try Data(contentsOf: zip.appendingPathExtension("sha256"))]
        let release: [String: Any] = ["tag_name": "v\(version)", "body": "", "assets": [
            ["name": zip.lastPathComponent, "url": "https://api.github.com/assets/1"], ["name": zip.lastPathComponent + ".sha256", "url": "https://api.github.com/assets/2"]]]
        let releaseData = try JSONSerialization.data(withJSONObject: release)
        let updater = AppUpdater(product: product, token: nil) { request in
            let path = request.url!.path
            let body = path.hasSuffix("/releases/latest") ? releaseData : files[path]
            return (body ?? Data(), HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
        // Read from the file each time: Bundle keeps what it read first.
        func shortVersion(of app: URL) -> String? {
            (NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")))?["CFBundleShortVersionString"] as? String
        }
        let current = try #require(AppVersion(shortVersion(of: installed) ?? ""))
        let restore = ProcessInfo.processInfo.environment["STUDIO_UPDATE_RESTORE"] == "1"
        let backup = root.appending(path: UUID().uuidString + ".app")
        if restore { try FileManager.default.copyItem(at: installed, to: backup) }
        defer { if restore { try? FileManager.default.removeItem(at: backup) } }
        let offered = try #require(try await updater.newer(than: current))
        let app = try await updater.download(offered, matching: installed)

        // AI Studio "quits": a process that has already ended stands for it.
        let gone = Process()
        gone.executableURL = URL(filePath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let swap = try AppUpdater.install(app, replacing: installed, after: gone.processIdentifier, reopen: false)
        swap.waitUntilExit()
        #expect(swap.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: app.deletingLastPathComponent().deletingLastPathComponent().path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
        #expect(!siblings.contains { $0.hasPrefix(".studio-update-") })
        #expect(shortVersion(of: installed) == version.description)
        try AppUpdater.verify(installed, signedLike: installed)
        if restore {
            let rollback = try AppUpdater.install(backup, replacing: installed, after: gone.processIdentifier, reopen: false)
            rollback.waitUntilExit()
            #expect(rollback.terminationStatus == 0)
            #expect(shortVersion(of: installed) == current.description)
            try AppUpdater.verify(installed, signedLike: installed)
        }
    }
}

/// AI Studio Code's update against its real GitHub releases, when `STUDIO_UPDATE_EDITOR_LIVE` names a folder
/// with `installed/AIStudioCode.app`, an older release's copy: the newest release is found in ai-da-tech/editor
/// without a token, downloaded, checked and swapped in, as the editor's Check for Updates does. Not opened.
@Suite struct LiveEditorUpdateTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_UPDATE_EDITOR_LIVE"] != nil))
    func theEditorUpdatesFromItsReleases() async throws {
        let root = URL(filePath: ProcessInfo.processInfo.environment["STUDIO_UPDATE_EDITOR_LIVE"]!)
        let installed = root.appending(path: "installed/AIStudioCode.app")
        func shortVersion(of app: URL) -> String? {
            (NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")))?["CFBundleShortVersionString"] as? String
        }
        let updater = AppUpdater(repository: "ai-da-tech/editor", product: "AIStudioCode", token: nil)
        let current = try #require(AppVersion(shortVersion(of: installed) ?? ""))
        let offered = try #require(try await updater.newer(than: current))
        try AppUpdater.checkReplaceable(installed)
        let app = try await updater.download(offered, matching: installed)
        let gone = Process()
        gone.executableURL = URL(filePath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let swap = try AppUpdater.install(app, replacing: installed, after: gone.processIdentifier, reopen: false)
        swap.waitUntilExit()
        #expect(shortVersion(of: installed) == offered.version.description)
        try AppUpdater.verify(installed, signedLike: installed)
    }
}
