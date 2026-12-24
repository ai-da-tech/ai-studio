import Foundation

/// A stack frame in the SDK or a downloaded package belongs to the application's analyzer.
/// Starting another analyzer in the directory containing that frame indexes unrelated files.
public enum DartAnalysisRoot {
    public static func isDependency(_ path: String, cache: String? = nil, sdk: String? = nil) -> Bool {
        if path.contains("/.pub-cache/") || path.contains("/dart-sdk/lib/") ||
            path.contains("/flutter/packages/flutter/lib/") { return true }
        return [cache, sdk].compactMap { $0 }.contains { folder in
            !folder.isEmpty && path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
    }

    /// With multiple independent apps, avoid sending a dependency to an arbitrary project.
    public static func owner(active: [String], packages: [String]) -> String? {
        let roots = Set(active)
        if roots.count == 1 { return roots.first }
        guard roots.isEmpty, Set(packages).count == 1 else { return nil }
        return packages.first
    }
}
