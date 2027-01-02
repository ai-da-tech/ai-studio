import Foundation

/// Offline observations. No installation, application launch or archive extraction to disk.
public struct APKInspection: Codable, Sendable {
    public enum Verification: String, Codable, Sendable { case verified, rejected, unavailable }
    public private(set) var verification: Verification = .unavailable
    public private(set) var signing = [String]()
    public private(set) var resources = [String]()
    public private(set) var flutter = [String]()
    public private(set) var application: [String]?
    public private(set) var components: [String]?
    public private(set) var resourceTable: [String]?
    public private(set) var dex = [String]()
    public private(set) var incomplete = false

    static func buildTool(_ name: String) -> String? {
        InspectionSDK().tool(name)
    }

    mutating func recordVerification(_ result: ProcessOutput) {
        guard !result.timedOut, result.completeData != nil else { return }
        let lines = result.output.split(separator: "\n")
        if result.status == 0 && lines.contains("Verifies") {
            verification = .verified
            signing = lines.filter {
                $0.hasPrefix("Verified using ") || $0.hasPrefix("Number of signers:") ||
                ($0.hasPrefix("Signer #") && $0.contains(" certificate SHA-256 digest:"))
            }.prefix(64).map(String.init)
        } else if result.status != 0 && lines.contains("DOES NOT VERIFY") {
            verification = .rejected
        }
    }

    static func inspect(_ url: URL, listing: String, modules: [String]) async throws -> Self {
        var report = Self()
        var counts = [String: Int]()
        var assets = 0
        for line in listing.split(separator: "\n") where !line.hasSuffix("/") {
            let parts = line.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }) else { continue }
            if line == "resources.arsc" { counts["resources.arsc", default: 0] += 1 }
            if parts.count == 3 && parts[0] == "res" {
                let key = "res/" + parts[1]
                if counts.count < 512 || counts[key] != nil { counts[key, default: 0] += 1 }
                else { report.incomplete = true }
            }
            if line.hasPrefix("assets/flutter_assets/") { assets += 1 }
            if parts.count == 3 && parts[0] == "lib" && parts[2] == "libflutter.so" {
                if report.flutter.count < 64 { report.flutter.append(String(line)) }
                else { report.incomplete = true }
            }
        }
        report.resources = counts.keys.sorted().map { "\($0) × \(counts[$0]!)" }
        if assets > 0 { report.flutter.append("assets/flutter_assets/ × \(assets)") }

        try Task.checkCancellation()
        if let tool = buildTool("aapt2") {
            if let tree = try? await dump(tool, ["xmltree", "--file", "AndroidManifest.xml", url.path]) {
                let settings = componentRows(tree, application: true)
                report.application = Array(settings.prefix(1))
                if settings.count > 1 { report.incomplete = true }
                let rows = componentRows(tree)
                report.components = Array(rows.prefix(512))
                if rows.count > 512 { report.incomplete = true }
            } else { report.incomplete = true }
            try Task.checkCancellation()
            if counts["resources.arsc"] != nil {
                if let table = try? await dump(tool, ["resources", "--no-values", url.path]) {
                    let rows = table.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { $0.hasPrefix("resource 0x") }.prefix(1001)
                    let names = Array(rows)
                    report.resourceTable = Array(names.prefix(1000))
                    if names.count > 1000 { report.incomplete = true }
                } else { report.incomplete = true }
            }
        }
        try Task.checkCancellation()
        if let tool = buildTool("apksigner"),
           let result = try? await ProcessRunner.run(tool, ["verify", "--verbose", "--print-certs", url.path],
               environment: AndroidBuildTool.javaHome().map { ["JAVA_HOME": $0] },
               timeout: .seconds(15), limit: 128 * 1024, retainData: true) {
            report.recordVerification(result)
        }
        let deadline = ContinuousClock.now + .seconds(15)
        if modules.count > 16 { report.incomplete = true }
        for name in modules.prefix(16) {
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { report.incomplete = true; break }
            guard name.utf8.count <= 255, !name.hasPrefix("-"),
                  !name.contains(where: { "*?[]\\\r\n".contains($0) }),
                  modules.firstIndex(of: name) == modules.lastIndex(of: name),
                  let file = try? await ProcessRunner.run("/usr/bin/unzip", ["-p", url.path, name],
                      timeout: min(left, .seconds(5)), limit: 16 * 1024 * 1024, retainData: true),
                  file.status == 0, !file.timedOut, let data = file.completeData,
                  let header = dexHeader(data) else { report.incomplete = true; continue }
            report.dex.append(name + " · " + header)
        }
        return report
    }

    private static func dump(_ tool: String, _ arguments: [String]) async throws -> String {
        let result = try await ProcessRunner.run(tool, ["dump"] + arguments, timeout: .seconds(10),
                                                 limit: 4 * 1024 * 1024, retainData: true)
        guard result.status == 0, !result.timedOut, result.completeData != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result.output
    }

    /// Keep direct component attributes only. A nested action name is not the component name.
    static func componentRows(_ tree: String, application: Bool = false) -> [String] {
        let keys = application
            ? ["debuggable", "allowBackup", "fullBackupContent", "dataExtractionRules", "usesCleartextTraffic",
               "networkSecurityConfig", "requestLegacyExternalStorage", "testOnly", "isGame", "permission"]
            : ["name", "exported", "enabled", "permission", "authorities", "process", "readPermission",
               "writePermission", "grantUriPermissions", "isolatedProcess", "foregroundServiceType", "targetActivity"]
        let kinds = application ? ["application"] : ["activity", "activity-alias", "service", "receiver", "provider"]
        var rows = [String]()
        let prefixes = ["A: android:", "A: http://schemas.android.com/apk/res/android:"]
        var current: String?
        for line in tree.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("E: ") {
                if let current { rows.append(current) }
                let name = text.dropFirst(3).prefix { !$0.isWhitespace && $0 != "(" }
                current = kinds.contains(String(name)) ? String(name) : nil
            } else if current != nil, let prefix = prefixes.first(where: { text.hasPrefix($0) }),
                      let separator = text.firstIndex(of: "=") {
                let key = text.dropFirst(prefix.count).prefix { $0 != "(" && $0 != "=" }
                if keys.contains(String(key)) {
                    current?.append(" · " + key + text[separator...])
                }
            }
        }
        if let current { rows.append(current) }
        return application ? rows.filter { $0 != "application" } : rows
    }

    /// Read declared table sizes only for standalone little-endian DEX headers.
    static func dexHeader(_ data: Data) -> String? {
        guard data.count >= 112, data.starts(with: "dex\n".utf8) else { return nil }
        let bytes = Array(data.prefix(112))
        let version = String(decoding: bytes[4...6], as: UTF8.self)
        guard ["035", "037", "038", "039", "040"].contains(version), bytes[7] == 0 else { return nil }
        func word(_ offset: Int) -> Int {
            (0..<4).reduce(0) { $0 | (Int(bytes[offset + $1]) << ($1 * 8)) }
        }
        guard word(32) == data.count, word(36) == 112, word(40) == 0x12345678 else { return nil }
        var rows = ["DEX " + version]
        for (index, table) in [("string_ids", 4), ("type_ids", 4), ("proto_ids", 12),
                               ("field_ids", 8), ("method_ids", 8), ("class_defs", 32)].enumerated() {
            let count = word(56 + index * 8), start = word(60 + index * 8)
            guard count == 0 ? start == 0 :
                start >= 112 && start.isMultiple(of: 4) && start + count * table.1 <= data.count else { return nil }
            rows.append("\(table.0)=\(count)")
        }
        return rows.joined(separator: " · ")
    }
}
