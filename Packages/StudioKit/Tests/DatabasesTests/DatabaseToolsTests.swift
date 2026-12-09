import Foundation
import Testing
@testable import Databases

@Test func mongoToolsComeFromMongoDBsFeed() throws {
    let json = try JSONSerialization.jsonObject(with: Data(#"""
    {"versions":[{"version":"100.20.1","downloads":[
      {"name":"ubuntu2404","arch":"x86_64","archive":{"url":"https://fastdl.mongodb.org/x.tgz","sha256":"\#(String(repeating: "c", count: 64))"}},
      {"name":"macos","arch":"arm64","archive":{"url":"https://fastdl.mongodb.org/tools/db/mongodb-database-tools-macos-arm64-100.20.1.zip","sha256":"\#(String(repeating: "d", count: 64))"}}]}]}
    """#.utf8))
    let release = try #require(DatabaseToolPackage.mongoToolsRelease(in: json))
    #expect(release.tag == "100.20.1" && release.archive.lastPathComponent == "mongodb-database-tools-macos-arm64-100.20.1.zip")
    #expect(release.sha256.hasPrefix("dddd"))
}

@Test func everyProgramHasItsPackage() {
    for tool in SQLCommandLine.Tool.allCases where tool != .mariadb && tool != .mariadbDump {
        #expect(DatabaseToolPackage.package(for: tool.rawValue) != nil, "\(tool.rawValue)")
    }
    #expect(DatabaseToolPackage.package(for: "mongorestore") == .mongoTools)
    #expect(DatabaseToolPackage.package(for: "mongosh") == .mongosh)
}

/// `STUDIO_TOOLS_LIVE=1` installs each package that comes from a release — sqlcmd and ClickHouse from GitHub, mongosh
/// from GitHub, MongoDB's database tools from MongoDB's feed — into a scratch folder and runs its program.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_TOOLS_LIVE"] != nil), .timeLimit(.minutes(40)),
      arguments: [(DatabaseToolPackage.sqlcmd, "sqlcmd"), (.clickhouse, "ClickHouse"), (.mongosh, "."), (.mongoTools, "mongodump")])
func packagesComeFromTheirReleases(_ package: DatabaseToolPackage, _ says: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "AI Studio \(package.rawValue) \(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: folder) }
    let tool = try #require(package.release)
    let scratch = ReleaseToolCopy.at(folder, of: tool)
    let installed = try await scratch.install(try await scratch.latest())
    let process = Process()
    process.executableURL = installed.executable
    process.arguments = ["--version"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "\(text)")
    #expect(text.contains(says), "\(installed.executable.path(percentEncoded: false)): \(text)")
}
