import Foundation

/// Keep the primary declaration first and bound the combined output from embedded bundles.
struct BundlePrivacy {
    private(set) var rows = [String]()
    var incomplete = false
    // Collect helper paths during the same bounded walk of Contents.
    private(set) var helperPaths = [String]()
    private(set) var helpersIncomplete = false
    private var remaining = 4 * 1024 * 1024
    static let limit = 1_048_576

    mutating func append(_ data: Data?, path: String) {
        guard let data, data.count <= Self.limit,
              let values = try? ArtifactInspection.privacyRows(data, path: path) else {
            incomplete = true
            return
        }
        let count = values.reduce(0) { $0 + $1.utf8.count + 1 }
        guard count <= remaining else { incomplete = true; return }
        remaining -= count
        rows += values
    }

    static func local(_ root: URL) -> Self {
        var result = Self()
        let contents = root.appending(path: "Contents")
        guard contents.resolvingSymlinksInPath().path == contents.path else {
            result.incomplete = true; result.helpersIncomplete = true
            return result
        }
        let primary = "Contents/Resources/PrivacyInfo.xcprivacy"
        var paths = [String]()
        var failed = false
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: contents, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles], errorHandler: { _, _ in failed = true; return true }) else {
            result.incomplete = true; result.helpersIncomplete = true
            return result
        }
        var visited = 0
        while let file = files.nextObject() as? URL {
            visited += 1
            if visited > 50_000 { result.incomplete = true; result.helpersIncomplete = true; break }
            if files.level > 24 { files.skipDescendants(); result.incomplete = true; result.helpersIncomplete = true; continue }
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else {
                files.skipDescendants()
                result.incomplete = true; result.helpersIncomplete = true
                continue
            }
            if values.isSymbolicLink == true { continue }
            guard values.isRegularFile == true else { continue }
            if file.lastPathComponent == "Info.plist", files.level >= 3 {
                let contents = file.deletingLastPathComponent()
                if contents.lastPathComponent == "Contents",
                   ["app", "appex", "xpc", "plugin", "bundle"].contains(contents.deletingLastPathComponent().pathExtension.lowercased()) {
                    if result.helperPaths.count < 32 {
                        result.helperPaths.append("Contents/" + file.pathComponents.suffix(files.level).joined(separator: "/"))
                    } else { result.helpersIncomplete = true }
                }
                continue
            }
            guard file.lastPathComponent == "PrivacyInfo.xcprivacy" else { continue }
            let relative = "Contents/" + file.pathComponents.suffix(files.level).joined(separator: "/")
            if relative == primary { continue }
            if paths.count == 31 { result.incomplete = true; continue }
            paths.append(relative)
        }
        if failed { result.incomplete = true; result.helpersIncomplete = true }
        for path in [primary] + paths.sorted() {
            let file = root.appending(path: path)
            guard file.resolvingSymlinksInPath().path == file.path,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            guard let handle = try? FileHandle(forReadingFrom: file) else { result.incomplete = true; continue }
            defer { try? handle.close() }
            result.append(try? handle.read(upToCount: limit + 1), path: path)
        }
        return result
    }

    static func archive(_ url: URL, listing: String, prefix: String,
                        directory: ZIPInventory.Directory? = nil) async throws -> Self {
        var result = Self()
        var paths = Set<String>(), duplicates = Set<String>()
        let primary = prefix + "PrivacyInfo.xcprivacy"
        for line in listing.split(separator: "\n") where line.hasPrefix(prefix) && line.hasSuffix("/PrivacyInfo.xcprivacy") {
            let path = String(line)
            guard ZIPInventory.isLiteralMemberPath(path) else { result.incomplete = true; continue }
            if path != primary && paths.count >= 32 && !paths.contains(path) { result.incomplete = true; continue }
            if !paths.insert(path).inserted { duplicates.insert(path); result.incomplete = true }
        }
        let ordered = (paths.remove(primary) == nil ? [] : [primary]) + paths.sorted()
        if ordered.count > 32 { result.incomplete = true }
        let deadline = ContinuousClock.now + .seconds(15)
        for path in ordered.prefix(32) where !duplicates.contains(path) {
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { result.incomplete = true; break }
            let data = try? await ZIPInventory.readMetadata(path, from: url, directory: directory,
                                                            timeout: min(left, .seconds(10)), limit: limit)
            result.append(data, path: path)
        }
        return result
    }
}
