import Foundation
import Testing
@testable import BuiltinTools

struct APKInspectionTests {
    private func sample() -> Data {
        var bytes = Data(repeating: 0, count: 144)
        bytes.replaceSubrange(0..<8, with: "dex\n039\0".utf8)
        bytes[32] = 144
        bytes[36] = 112
        bytes.replaceSubrange(40..<44, with: [0x78, 0x56, 0x34, 0x12])
        bytes[96] = 1
        bytes[100] = 112
        return bytes
    }

    @Test func tableBounds() {
        var bytes = sample()
        #expect(APKInspection.dexHeader(bytes)?.contains("class_defs=1") == true)
        bytes[96] = 2
        #expect(APKInspection.dexHeader(bytes) == nil)
        bytes[96] = 1
        bytes[100] = 1
        #expect(APKInspection.dexHeader(bytes) == nil)
        #expect(APKInspection.dexHeader(Data(bytes.prefix(80))) == nil)
    }

    @Test func signatureStates() {
        func parse(_ status: Int32, _ text: String, timeout: Bool = false) -> APKInspection {
            var report = APKInspection()
            report.recordVerification(ProcessOutput(status: status, output: text, timedOut: timeout, completeData: Data(text.utf8)))
            return report
        }
        let good = parse(0, "Verifies\nVerified using v2 scheme: true\nSigner #1 certificate DN: private\n")
        #expect(good.verification == .verified)
        #expect(good.signing == ["Verified using v2 scheme: true"])
        #expect(parse(1, "DOES NOT VERIFY").verification == .rejected)
        #expect(parse(1, "No JVM").verification == .unavailable)
        #expect(parse(0, "Verifies", timeout: true).verification == .unavailable)
    }

    @Test func archiveAndAgent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["AndroidManifest.xml", "classes.dex", "classes2.dex", "assets/flutter_assets/FontManifest.json",
                     "lib/arm64-v8a/libflutter.so", "res/layout/main.xml", "res/layout/demo.xml", "resources.arsc"]
        for path in paths {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (path == "classes.dex" ? sample() : Data("fixture".utf8)).write(to: file)
        }
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-q", "Demo.apk"] + paths, in: root)
        try #require(zip.status == 0)
        let file = root.appending(path: "Demo.apk")
        let result = try await InspectArtifactTool().call(.object(["path": .string(file.path)]))
        let report = try JSONDecoder().decode(MobilePackage.self, from: Data(result.content.utf8))
        let apk = try #require(report.apk)
        #expect(apk.incomplete)
        #expect(apk.dex.count == 1)
        #expect(apk.resources == ["res/layout × 2", "resources.arsc × 1"])
        #expect(apk.flutter == ["lib/arm64-v8a/libflutter.so", "assets/flutter_assets/ × 1"])
        #expect(apk.verification != .verified)
        #expect(report.sourceName == "Demo.apk" && report.scope == "archiveListing")
        #expect(report.limitations?.contains("signatureAndTrustUnverified") == false)
        let again = try JSONDecoder().decode(MobilePackage.self, from: JSONEncoder().encode(report))
        #expect(again.sourceName == report.sourceName && again.limitations == report.limitations)
        let duplicate = try await APKInspection.inspect(file, listing: "", modules: ["classes.dex", "classes.dex"])
        #expect(duplicate.incomplete && duplicate.dex.isEmpty)
    }

    @Test func legacySnapshot() throws {
        let old = #"{"platform":"Android","manifest":"AndroidManifest.xml","libraries":[],"modules":[],"manifestDetails":[]}"#
        let legacy = try JSONDecoder().decode(MobilePackage.self, from: Data(old.utf8))
        #expect(legacy.apk == nil && legacy.sourceName == nil && legacy.scope == nil && legacy.limitations == nil)
    }
}

extension APKInspectionTests {
    @Test func componentAttributes() {
        let tree = """
        E: application
          A: android:debuggable(0x0101000f)=false
          A: android:usesCleartextTraffic=true
          E: activity (line=3)
            A: android:name(0x01010003)=".Main"
            A: android:exported(0x01010010)=true
            E: intent-filter
              E: action
                A: android:name="android.intent.action.MAIN"
          E: service
            A: http://schemas.android.com/apk/res/android:name=".Sync"
        """
        #expect(APKInspection.componentRows(tree, application: true) == [
            "application · debuggable=false · usesCleartextTraffic=true"
        ])
        #expect(APKInspection.componentRows(tree) == [
            "activity · name=\".Main\" · exported=true", "service · name=\".Sync\""
        ])
    }

    @Test(arguments: ["Info.plist", "PlugIns/Share.appex/Info.plist", "PrivacyInfo.xcprivacy"])
    func ipaDeclaredSizeMismatch(first: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = "Payload/Demo.app/"
        let leaves = ["Info.plist", "PlugIns/Share.appex/Info.plist", "PrivacyInfo.xcprivacy"]
        let paths = ([first] + leaves.filter { $0 != first }).map { prefix + $0 }
        for path in paths {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fields: [String: Any] = ["CFBundleIdentifier": "org.example.demo", "NSPrivacyTracking": false]
            try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0).write(to: file)
        }
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-q", "Demo.ipa"] + paths, in: root)
        try #require(zip.status == 0)
        let url = root.appending(path: "Demo.ipa")
        let valid = try await MobilePackage.inspect(url)
        #expect(valid.ipa?.bundles.count == 2)
        #expect(valid.privacy?.isEmpty == false)
        var data = try Data(contentsOf: url)
        let central = try #require(data.range(of: Data([0x50, 0x4b, 1, 2]))).lowerBound
        data[22] ^= 1
        data[central + 24] ^= 1
        try data.write(to: url)
        let report = try await MobilePackage.inspect(url)
        let ipa = try #require(report.ipa)
        let privacy = first == "PrivacyInfo.xcprivacy"
        #expect(ipa.incomplete == !privacy)
        #expect(ipa.bundles.count == (privacy ? 2 : 1))
        #expect(report.privacyIncomplete == (privacy ? true : nil))
        #expect(report.privacy == (privacy ? nil : valid.privacy))
        #expect(report.manifestDetails.isEmpty == (first == "Info.plist"))
        if first == "Info.plist" {
            await #expect(throws: CocoaError.self) { try await valid.decodedManifest(at: url) }
        }
    }

    @Test func embeddedIOSBundles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = "Payload/Demo.app/"
        let paths = ["Info.plist", "PlugIns/Share.appex/Info.plist", "Watch/Watch.app/Info.plist",
                     "AppClips/Clip.app/Info.plist", "Frameworks/Flutter.framework/Flutter",
                     "Frameworks/App.framework/flutter_assets/test", "Frameworks/Bad.framework/Info.plist"]
        for path in paths {
            let file = root.appending(path: prefix + path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleIdentifier": "org.example.demo", "UIBackgroundModes": ["audio"],
                "UIFileSharingEnabled": true, "BGTaskSchedulerPermittedIdentifiers": ["org.example.sync"],
                "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services"], "unrelated": "omit-me"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try (path.hasPrefix("Frameworks/") ? Data() : data).write(to: file)
        }
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "Demo.ipa", "Payload"], in: root)
        try #require(zip.status == 0)
        let url = root.appending(path: "Demo.ipa")
        let result = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let package = try JSONDecoder().decode(MobilePackage.self, from: Data(result.content.utf8))
        let ipa = try #require(package.ipa)
        #expect(ipa.incomplete)
        #expect(ipa.bundles.count == 4)
        #expect(ipa.bundles.allSatisfy { $0.contains("UIFileSharingEnabled") && $0.contains("org.example.sync") })
        #expect(ipa.bundles.contains { $0.contains("Share.appex") && $0.contains("com.apple.share-services") })
        #expect(ipa.flutter.count == 2)
        #expect(!result.content.contains("omit-me"))
        let duplicate = prefix + paths[1]
        let scan = try await IPAInspection.inspect(url, listing: duplicate + "\n" + duplicate, manifest: prefix + paths[0])
        #expect(scan.incomplete && scan.bundles.count == 1)
    }
}

extension APKInspectionTests {
    @Test func inspectionWithoutDeviceTools() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = InspectionSDK(environment: ["ANDROID_HOME": root.path], home: root.path)
        #expect(!sdk.installed)
        for name in ["build-tools/36.0.0/aapt2", "build-tools/36.0.0/apksigner", "cmdline-tools/latest/bin/sdkmanager"] {
            let file = root.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        #expect(sdk.installed)
        #expect(sdk.manager?.root == root.path)
        #expect(InspectionSDK.latestPackage("build-tools;9.0.0 | a\n build-tools;36.0.0 | b\nbuild-tools;37.0.0-rc1 | c") == "build-tools;36.0.0")
        #expect(InspectionSDK.latestPackage("build-tools;1.2.3;extra | b") == nil)
    }
}
