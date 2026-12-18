import Foundation
import Synchronization
import Testing
@testable import Updates

/// A tiny app bundle, signed ad hoc: its designated requirement is its own code, so only a copy of it meets it.
private func makeApp(in folder: URL, saying text: String) throws -> URL {
    let app = folder.appending(path: "AIStudio.app")
    let macOS = app.appending(path: "Contents/MacOS")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    try """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>tech.ai-da.studio.test</string>
    <key>CFBundleExecutable</key><string>AIStudio</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    </dict></plist>
    """.write(to: app.appending(path: "Contents/Info.plist"), atomically: true, encoding: .utf8)
    let executable = macOS.appending(path: "AIStudio")
    try "#!/bin/sh\necho \(text)\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
    try AppUpdater.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path(percentEncoded: false)])
    return app
}

private func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "updates-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func zip(_ app: URL) throws -> Data {
    let zip = app.deletingLastPathComponent().appending(path: "app.zip")
    try AppUpdater.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path(percentEncoded: false), zip.path(percentEncoded: false)])
    return try Data(contentsOf: zip)
}

private func serving(_ files: [String: Data], release: [String: Any]) -> UpdateTransport {
    let releaseData = try! JSONSerialization.data(withJSONObject: release)
    return { request in
        let path = request.url!.path
        let body = path.hasSuffix("/releases/latest") ? releaseData : files[path]
        return (body ?? Data(), HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
    }
}

private func release(_ tag: String, prerelease: Bool = false) -> [String: Any] {
    let version = AppVersion(tag)!
    let name = AppRelease.archiveName(version)
    let editor = AppRelease.archiveName(version, product: "AIStudioCode")
    return ["tag_name": tag, "body": "What's new.", "prerelease": prerelease, "html_url": "https://github.com/acme/app/releases/\(tag)",
            "assets": [["name": name, "url": "https://api.github.com/assets/1"], ["name": name + ".sha256", "url": "https://api.github.com/assets/2"],
                       ["name": editor, "url": "https://api.github.com/assets/3"], ["name": editor + ".sha256", "url": "https://api.github.com/assets/4"]]]
}

@Suite struct UpdatesTests {
    @Test func versionsCompareByTheirNumbers() {
        #expect(AppVersion("v0.10.0")! > AppVersion("0.9.3")!)
        #expect(AppVersion("1.0")! == AppVersion("1.0.0")!)
        #expect(AppVersion("0.2.0-beta")! == AppVersion("0.2.0")!)
        #expect(AppVersion("main") == nil)
    }

    @Test func onlyANewerPublishedReleaseIsOffered() async throws {
        let current = AppVersion("0.1.0")!
        #expect(try await AppUpdater(token: nil, transport: serving([:], release: release("v0.2.0"))).newer(than: current)?.version == AppVersion("0.2.0"))
        #expect(try await AppUpdater(token: nil, transport: serving([:], release: release("v0.1.0"))).newer(than: current) == nil)
        #expect(try await AppUpdater(token: nil, transport: serving([:], release: release("v0.3.0", prerelease: true))).newer(than: current) == nil)
        await #expect(throws: UpdateError.self) {
            var bare = release("v0.2.0")
            bare["assets"] = []
            _ = try await AppUpdater(token: nil, transport: serving([:], release: bare)).newer(than: current)
        }
    }

    @Test func eachAppTakesItsOwnArchiveOfTheRelease() async throws {
        let current = AppVersion("0.1.0")!
        let studio = try await AppUpdater(token: nil, transport: serving([:], release: release("v0.2.0"))).newer(than: current)
        let editor = try await AppUpdater(product: "AIStudioCode", token: nil, transport: serving([:], release: release("v0.2.0"))).newer(than: current)
        #expect(studio?.archive.path == "/assets/1")
        #expect(editor?.archive.path == "/assets/3")
        #expect(editor?.checksum.path == "/assets/4")
    }

    @Test func aReleaseSignedLikeThisCopyIsUnpackedAndOthersAreRefused() async throws {
        let installed = try makeApp(in: try folder(), saying: "installed")
        // The release holds the same app: it meets the installed one's requirement.
        let same = try zip(installed)
        let files = ["/assets/1": same, "/assets/2": Data("\(AppUpdater.sha256(same))  AIStudio-0.2.0.zip\n".utf8)]
        let updater = AppUpdater(token: "t", transport: serving(files, release: release("v0.2.0")))
        let offered = try #require(try await updater.newer(than: AppVersion("0.1.0")!))
        let unpacked = try await updater.download(offered, matching: installed)
        defer { AppUpdater.discardDownload(unpacked) }
        let root = unpacked.deletingLastPathComponent().deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["app"])
        #expect(unpacked.lastPathComponent == "AIStudio.app")
        #expect(FileManager.default.fileExists(atPath: unpacked.appending(path: "Contents/MacOS/AIStudio").path(percentEncoded: false)))

        // With a fetch that reports progress: its bytes, then each check in turn.
        let steps = Mutex<[UpdateStep]>([])
        let fetch: UpdateProgressTransport = { request, progress in
            let (data, answer) = try await serving(files, release: release("v0.2.0"))(request)
            progress(Int64(data.count / 2), Int64(data.count))
            progress(Int64(data.count), Int64(data.count))
            return (data, answer)
        }
        let second = try await updater.download(offered, matching: installed, fetch: fetch) { step in steps.withLock { $0.append(step) } }
        AppUpdater.discardDownload(second)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        let size = Int64(same.count)
        #expect(steps.withLock { $0 } == [.downloading(received: 0, total: nil), .downloading(received: size / 2, total: size),
                                         .downloading(received: size, total: size), .checkingChecksum, .unpacking, .checkingSignature])

        // A changed archive: the checksum doesn't match.
        let tampered = AppUpdater(token: "t", transport: serving(["/assets/1": same + Data([0]), "/assets/2": files["/assets/2"]!], release: release("v0.2.0")))
        await #expect(throws: UpdateError.self) { _ = try await tampered.download(offered, matching: installed) }

        // Another build, signed by someone else: its checksum is right, its signature isn't this copy's.
        let other = try zip(try makeApp(in: try folder(), saying: "other"))
        let foreign = AppUpdater(token: "t", transport: serving(["/assets/1": other, "/assets/2": Data(AppUpdater.sha256(other).utf8)], release: release("v0.2.0")))
        do {
            _ = try await foreign.download(offered, matching: installed)
            Issue.record("A differently signed app was accepted.")
        } catch let error as UpdateError {
            #expect(error.message.contains("isn’t signed like"))
        }
    }
}

@Test func aCopyThatCantBeReplacedIsToldBeforeQuitting() throws {
    #expect(throws: UpdateError.self) { try AppUpdater.checkReplaceable(URL(filePath: "/private/var/folders/x/AppTranslocation/ABC/d/AIStudio.app")) }
    #expect(throws: UpdateError.self) { try AppUpdater.checkReplaceable(URL(filePath: "/System/Applications/AIStudio.app")) }
    try AppUpdater.checkReplaceable(FileManager.default.temporaryDirectory.appending(path: "AIStudio.app"))
}

/// A real download through URLSession reports its bytes as they come: `STUDIO_UPDATE_LIVE=<a release asset's URL>`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_UPDATE_LIVE"] != nil), .timeLimit(.minutes(5)))
func aDownloadReportsItsProgress() async throws {
    let url = try #require(ProcessInfo.processInfo.environment["STUDIO_UPDATE_LIVE"].flatMap(URL.init(string:)))
    let reports = Mutex<[(Int64, Int64?)]>([])
    let (data, answer) = try await urlSessionProgressTransport(URLRequest(url: url)) { received, total in reports.withLock { $0.append((received, total)) } }
    let seen = reports.withLock { $0 }
    print("reports:", seen.count, "bytes:", data.count, "total:", seen.last?.1 ?? -1)
    #expect(answer.statusCode == 200)
    #expect(seen.count > 10)
    #expect(seen.last?.0 == Int64(data.count) && seen.last?.1 == Int64(data.count))
}

@Test func drainsLargeDiagnosticsBeforeWaiting() throws {
    #expect(throws: UpdateError.self) {
        try AppUpdater.run("/bin/sh", ["-c", "head -c 262144 /dev/zero >&2; exit 1"])
    }
}

@Test func missingReplacementRestoresInstalledApp() throws {
    let root = try folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let installed = try makeApp(in: root, saying: "original")
    let stage = root.appending(path: "staging folder")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    let gone = Process()
    gone.executableURL = URL(filePath: "/usr/bin/true")
    try gone.run()
    gone.waitUntilExit()
    #expect(throws: UpdateError.self) {
        try AppUpdater.run("/bin/sh", ["-c", AppUpdater.swapScript, "test", installed.path, stage.path,
                                      String(gone.processIdentifier), "no", "failed"])
    }
    try AppUpdater.verify(installed, signedLike: installed)
    #expect(!FileManager.default.fileExists(atPath: stage.path))
}
