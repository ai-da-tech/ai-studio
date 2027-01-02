import Foundation

/// Declarations from the app and embedded bundles. Profiles remain an explicit separate action.
public struct IPAInspection: Codable, Sendable {
    public private(set) var bundles = [String]()
    public private(set) var flutter = [String]()
    public private(set) var incomplete = false
    /// Signed entitlements of the main executable; nil in reports saved before they were read.
    public private(set) var entitlements: [String]?
    public private(set) var carPlay: [String]?

    static func inspect(_ url: URL, listing: String, manifest: String,
                        directory: ZIPInventory.Directory? = nil) async throws -> Self {
        var result = Self()
        let root = String(manifest.dropLast("Info.plist".count))
        var paths = Set([manifest]), duplicates = Set<String>()
        var assetCount = 0
        for line in listing.split(separator: "\n") where line.hasPrefix(root) {
            let path = String(line)
            let relative = line.dropFirst(root.count)
            if relative == "Frameworks/Flutter.framework/Flutter" {
                if result.flutter.isEmpty { result.flutter.append(path) } else { result.incomplete = true }
            }
            if relative.hasPrefix("Frameworks/App.framework/flutter_assets/"), !line.hasSuffix("/") { assetCount += 1 }
            guard path != manifest, path.hasSuffix("/Info.plist"),
                  [".app/", ".appex/", ".framework/", ".bundle/"].contains(where: { path.hasSuffix($0 + "Info.plist") })
            else { continue }
            if paths.count >= 32 && !paths.contains(path) { result.incomplete = true; continue }
            if !paths.insert(path).inserted { duplicates.insert(path); result.incomplete = true }
        }
        if assetCount > 0 { result.flutter.append("App.framework/flutter_assets/ × \(assetCount)") }
        let deadline = ContinuousClock.now + .seconds(15)
        var budget = 1_048_576
        paths.remove(manifest)
        for path in [manifest] + paths.sorted() where !duplicates.contains(path) {
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { result.incomplete = true; break }
            guard let data = try? await ZIPInventory.readMetadata(path, from: url, directory: directory, timeout: min(left, .seconds(5))),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { result.incomplete = true; continue }
            var fields = [String: Any]()
            if path == manifest {
                let signed = await Self.signedEntitlements(url, root: root, info: info, directory: directory, until: deadline)
                if signed.incomplete { result.incomplete = true }
                result.entitlements = signed.values.map(AppleEntitlements.rows) ?? (signed.incomplete ? nil : [])
                let carPlay = AppleEntitlements.carPlay(info: info, entitlements: signed.values)
                result.carPlay = carPlay.isEmpty ? nil : carPlay
            }
            for key in ["CFBundleIdentifier", "CFBundleExecutable", "CFBundleShortVersionString", "CFBundleVersion",
                        "MinimumOSVersion", "CFBundlePackageType", "CFBundleURLTypes", "LSApplicationQueriesSchemes",
                        "UIBackgroundModes", "UIDeviceFamily", "UIRequiredDeviceCapabilities", "NSAppTransportSecurity",
                        "CFBundleDocumentTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations",
                        "NSBonjourServices", "UIFileSharingEnabled", "LSSupportsOpeningDocumentsInPlace",
                        "UISupportsDocumentBrowser", "BGTaskSchedulerPermittedIdentifiers",
                        "WKCompanionAppBundleIdentifier", "NSAppClip", "NSSupportsLiveActivities"] {
                fields[key] = info[key]
            }
            if let ext = info["NSExtension"] as? [String: Any] {
                fields["NSExtensionPointIdentifier"] = ext["NSExtensionPointIdentifier"]
            }
            for key in info.keys where key.hasPrefix("NS") && key.hasSuffix("UsageDescription") { fields[key] = info[key] }
            guard JSONSerialization.isValidJSONObject(fields),
                  let encoded = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
            else { result.incomplete = true; continue }
            budget -= path.utf8.count + encoded.count + 1
            guard budget >= 0 else { result.incomplete = true; break }
            result.bundles.append(path + "\n" + String(decoding: encoded, as: UTF8.self))
        }
        return result
    }

    static let maxExecutable = 256 << 20

    /// Reads the main executable named by CFBundleExecutable; oversized or unreadable binaries leave the report partial.
    static func signedEntitlements(_ url: URL, root: String, info: [String: Any], directory: ZIPInventory.Directory?,
                                   until deadline: ContinuousClock.Instant) async -> (values: [String: Any]?, incomplete: Bool) {
        guard let name = info["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/") else { return (nil, false) }
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero,
              let data = try? await ZIPInventory.readMetadata(root + name, from: url, directory: directory,
                                                              timeout: min(left, .seconds(10)), limit: maxExecutable)
        else { return (nil, true) }
        return (AppleEntitlements.signed(data), false)
    }
}
