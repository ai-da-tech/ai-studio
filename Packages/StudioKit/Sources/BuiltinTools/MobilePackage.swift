import Foundation

/// Archive members never become filesystem paths.
public struct MobilePackage: Sendable, Codable {
    public let platform: String
    public let manifest: String
    public let libraries: [String]
    public let modules: [String]
    public private(set) var ipa: IPAInspection?
    public private(set) var apk: APKInspection?
    public private(set) var privacy: [String]?
    public private(set) var privacyIncomplete: Bool?
    public private(set) var manifestDetails: [String] = []
    /// Shared report fields, as in ArtifactInspection. Absent in reports saved before they existed.
    public private(set) var sourceName: String?
    public private(set) var scope: String?
    public private(set) var limitations: [String]?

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
        let directory = android ? nil : try? ZIPInventory.directory(at: url)
        // Missing SDK tools or malformed metadata must not hide the package inventory.
        report.manifestDetails = (try? await report.details(url, android: android, directory: directory)) ?? []
        if android {
            report.apk = try await APKInspection.inspect(url, listing: result.output, modules: report.modules)
        } else {
            report.ipa = try await IPAInspection.inspect(url, listing: result.output, manifest: report.manifest, directory: directory)
            let prefix = String(report.manifest.dropLast("Info.plist".count))
            let scan = try await BundlePrivacy.archive(url, listing: result.output, prefix: prefix, directory: directory)
            report.privacy = scan.rows.isEmpty ? nil : scan.rows
            report.privacyIncomplete = scan.incomplete ? true : nil
        }
        try Task.checkCancellation()
        report.sourceName = url.lastPathComponent
        report.scope = "archiveListing"
        var limitations = report.privacyIncomplete == true ? ["partialReport"] : []
        if report.manifestDetails.isEmpty { limitations.append("manifestDetailsUnavailable") }
        if !android { limitations.append("signatureAndTrustUnverified") }
        report.limitations = limitations
        return report
    }

    public func decodedManifest(at url: URL) async throws -> String {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              url.pathExtension.lowercased() == (platform == "Android" ? "apk" : "ipa") else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let android = platform == "Android"
        let directory = android ? nil : try? ZIPInventory.directory(at: url)
        let lines = try await details(url, android: android, directory: directory, full: true)
        guard let text = lines.first, !text.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return text
    }

    private func details(_ url: URL, android: Bool, directory: ZIPInventory.Directory?, full: Bool = false) async throws -> [String] {
        let limit = 2 * 1024 * 1024
        if android {
            guard let tool = APKInspection.buildTool("aapt2") else { return [] }
            let arguments = full ? ["dump", "xmltree", "--file", manifest, url.path] : ["dump", "badging", url.path]
            let dump = try await ProcessRunner.run(tool, arguments, timeout: .seconds(15), limit: limit)
            guard !dump.timedOut, dump.status == 0, dump.output.utf8.count < limit else { return [] }
            if full { return [dump.output] }
            let keys = ["package:", "sdkVersion:", "targetSdkVersion:", "application-label:",
                        "uses-permission:", "uses-feature:", "launchable-activity:"]
            return dump.output.split(separator: "\n").filter { line in keys.contains { line.hasPrefix($0) } }.map(String.init)
        }
        let data = try await ZIPInventory.readMetadata(manifest, from: url, directory: directory,
                                                       timeout: .seconds(10), limit: limit)
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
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
