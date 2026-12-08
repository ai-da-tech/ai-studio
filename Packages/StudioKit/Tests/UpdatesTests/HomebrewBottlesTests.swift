import Foundation
import Testing
@testable import Updates

@Test func aBottleIsPickedForThisMacsRelease() throws {
    let json = try JSONSerialization.jsonObject(with: Data(#"""
    {"name":"libpq","versions":{"stable":"19.0"},"revision":1,"dependencies":["openssl@4"],
     "bottle":{"stable":{"files":{
       "arm64_tahoe":{"url":"https://ghcr.io/v2/homebrew/core/libpq/blobs/sha256:aa","sha256":"\#(String(repeating: "a", count: 64))"},
       "arm64_sequoia":{"url":"https://ghcr.io/v2/homebrew/core/libpq/blobs/sha256:bb","sha256":"\#(String(repeating: "b", count: 64))"}}}}}
    """#.utf8))
    let tahoe = try #require(HomebrewBottles.bottle(in: json, tags: HomebrewBottles.tags(major: 26)))
    #expect(tahoe.version == "19.0_1" && tahoe.dependencies == ["openssl@4"] && tahoe.sha256.hasPrefix("aaaa"))
    // A newer macOS than Homebrew builds for takes the newest it has.
    #expect(HomebrewBottles.bottle(in: json, tags: HomebrewBottles.tags(major: 27))?.sha256.hasPrefix("aaaa") == true)
    #expect(HomebrewBottles.bottle(in: json, tags: HomebrewBottles.tags(major: 15))?.sha256.hasPrefix("bbbb") == true)
    #expect(HomebrewBottles.bottle(in: json, tags: HomebrewBottles.tags(major: 14)) == nil)
}

/// `STUDIO_TOOLS_LIVE=1` pours libpq and mysql-client with what they need from Homebrew into a scratch folder whose
/// path has a space, as Application Support's has, and runs them.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_TOOLS_LIVE"] != nil), .timeLimit(.minutes(20)))
func bottlesPourAndRun() async throws {
    let prefix = FileManager.default.temporaryDirectory.appending(path: "AI Studio bottles \(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: prefix) }
    let bottles = HomebrewBottles(prefix: prefix)
    for (formula, program) in [("libpq", "pg_dump"), ("mysql-client", "mysqldump")] {
        let start = Date.now
        try await bottles.install(formula, progress: { name in print("pour \(name) at \(Int(Date.now.timeIntervalSince(start)))s") })
        print("\(formula) done in \(Int(Date.now.timeIntervalSince(start)))s")
        #expect(bottles.isInstalled(formula))
        let process = Process()
        process.executableURL = bottles.opt(formula).appending(path: "bin/\(program)")
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "\(program): \(output)")
        #expect(output.contains(program == "pg_dump" ? "PostgreSQL" : "Ver"))
    }
}
