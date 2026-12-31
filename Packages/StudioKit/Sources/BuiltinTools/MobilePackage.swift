import Foundation

/// Archive members never become filesystem paths.
public struct MobilePackage: Sendable, Encodable {
    public let platform: String
    public let manifest: String
    public let libraries: [String]
    public let modules: [String]
    public private(set) var manifestDetails: [String] = []

    public static func inspect(_ url: URL) async throws -> Self {
        guard url.isFileURL, ["apk", "ipa"].contains(url.pathExtension.lowercased()),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ToolFailure("Expected an APK or IPA file.")
        }
        let limit = 16 * 1024 * 1024
        let result = try await ProcessRunner.run("/usr/bin/unzip", ["-Z1", url.path],
                                                 timeout: .seconds(15), limit: limit)
        guard !result.timedOut, result.status == 0, result.output.utf8.count < limit else {
            throw ToolFailure("Unreadable or oversized package index.")
        }
        let android = url.pathExtension.lowercased() == "apk"
        var report = try inventory(result.output, android: android)
        // Missing SDK tools or malformed metadata must not hide the package inventory.
        report.manifestDetails = (try? await report.details(url, android: android)) ?? []
        try Task.checkCancellation()
        return report
    }

    public func decodedManifest(at url: URL) async throws -> String {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              url.pathExtension.lowercased() == (platform == "Android" ? "apk" : "ipa") else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let lines = try await details(url, android: platform == "Android", full: true)
        guard let text = lines.first, !text.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    private func details(_ url: URL, android: Bool, full: Bool = false) async throws -> [String] {
        let limit = 2 * 1024 * 1024
        if android {
            guard let root = AndroidSDK.find()?.root else { return [] }
            let folder = URL(filePath: root).appending(path: "build-tools")
            let versions = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            guard let tool = versions.map({ folder.appending(path: $0 + "/aapt2").path })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
            let arguments = full ? ["dump", "xmltree", "--file", manifest, url.path] : ["dump", "badging", url.path]
            let dump = try await ProcessRunner.run(tool, arguments, timeout: .seconds(15), limit: limit)
            guard !dump.timedOut, dump.status == 0, dump.output.utf8.count < limit else { return [] }
            if full { return [dump.output] }
            let keys = ["package:", "sdkVersion:", "targetSdkVersion:", "application-label:",
                        "uses-permission:", "uses-feature:", "launchable-activity:"]
            return dump.output.split(separator: "\n").filter { line in keys.contains { line.hasPrefix($0) } }.map(String.init)
        }
        // unzip interprets patterns even when invoked without a shell.
        guard !manifest.contains(where: { "*?[]\\".contains($0) }) else { return [] }
        let plist = try await ProcessRunner.run("/usr/bin/unzip", ["-p", url.path, manifest],
                                                timeout: .seconds(10), limit: limit, retainData: true)
        guard !plist.timedOut, plist.status == 0, let data = plist.completeData,
              let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        if full {
            let xml = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            guard xml.count <= limit else { return [] }
            return [String(decoding: xml, as: UTF8.self)]
        }
        let keys = ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleShortVersionString",
                    "CFBundleVersion", "MinimumOSVersion", "CFBundleExecutable"]
            + info.keys.filter { $0.hasPrefix("NS") && $0.hasSuffix("UsageDescription") }.sorted()
        return keys.compactMap { key in
            guard let value = info[key] as? String else { return nil }
            return key + " = " + value
        }
    }

    static func inventory(_ listing: String, android: Bool) throws -> Self {
        let paths = listing.split(separator: "\n").map { $0.split(separator: "/", omittingEmptySubsequences: false) }
        if android {
            guard paths.contains(["AndroidManifest.xml"]) else { throw ToolFailure("Missing Android manifest.") }
            let libraries = paths.filter { $0.count == 3 && $0[0] == "lib" && $0[2].hasSuffix(".so") }
                .map { $0.dropFirst().joined(separator: "/") }
            let dex = paths.compactMap { $0.count == 1 && $0[0].hasSuffix(".dex") ? String($0[0]) : nil }
            return Self(platform: "Android", manifest: "AndroidManifest.xml", libraries: libraries.sorted(), modules: dex.sorted())
        }
        let manifests = paths.filter {
            $0.count == 3 && $0[0] == "Payload" && $0[1].hasSuffix(".app") && $0[2] == "Info.plist"
        }
        guard manifests.count == 1, let manifest = manifests.first else { throw ToolFailure("Expected one iOS application.") }
        var libraries = Set<String>(), extensions = Set<String>()
        for path in paths where path.count >= 4 && path.starts(with: manifest.prefix(2)) {
            let name = String(path[3])
            if path[2] == "Frameworks", name.hasSuffix(".framework") || name.hasSuffix(".dylib") {
                libraries.insert(name)
            }
            if path[2] == "PlugIns", name.hasSuffix(".appex") { extensions.insert(name) }
        }
        return Self(platform: "iOS", manifest: manifest.joined(separator: "/"),
                    libraries: libraries.sorted(), modules: extensions.sorted())
    }
}
