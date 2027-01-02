import Foundation

/// Discovery is independent of device tools. Only local SDK roots are searched.
public struct InspectionSDK: Sendable {
    let roots: [String]
    public init(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) {
        roots = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], home + "/Library/Android/sdk"]
            .compactMap { $0 }.filter { $0.hasPrefix("/") }
    }

    private func versions(_ folder: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
    }

    func tool(_ name: String) -> String? {
        for root in roots {
            let folder = root + "/build-tools"
            for version in versions(folder) {
                let path = folder + "/" + version + "/" + name
                if FileManager.default.isExecutableFile(atPath: path) { return path }
            }
        }
        return nil
    }

    public var installed: Bool { tool("aapt2") != nil && tool("apksigner") != nil }

    public var manager: (path: String, root: String)? {
        for root in roots {
            let folder = root + "/cmdline-tools"
            for version in ["latest"] + versions(folder) {
                let path = folder + "/" + version + "/bin/sdkmanager"
                if FileManager.default.isExecutableFile(atPath: path) { return (path, root) }
            }
        }
        return nil
    }

    public static var javaEnvironment: [String: String] {
        AndroidBuildTool.javaHome().map { ["JAVA_HOME": $0] } ?? [:]
    }

    static func latestPackage(_ listing: String) -> String? {
        listing.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let name = String(line.prefix { $0 != "|" }).trimmingCharacters(in: .whitespaces)
            guard name.hasPrefix("build-tools;") else { return nil }
            let parts = name.dropFirst("build-tools;".count).split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            return name
        }.max { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func latestBuildTools() async throws -> String {
        guard let manager else { throw CocoaError(.fileNoSuchFile) }
        let result = try await ProcessRunner.run(manager.path, ["--sdk_root=" + manager.root, "--list", "--channel=0"],
            environment: Self.javaEnvironment, timeout: .seconds(60), limit: 4_194_304, retainData: true)
        guard result.status == 0, !result.timedOut, result.completeData != nil,
              let name = Self.latestPackage(result.output) else { throw CocoaError(.fileReadUnknown) }
        return name
    }
}
