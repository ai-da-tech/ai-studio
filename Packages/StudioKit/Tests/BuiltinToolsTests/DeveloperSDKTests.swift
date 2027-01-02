import CryptoKit
import Foundation
import Testing
@testable import BuiltinTools

struct DeveloperSDKTests {
    @Test(arguments: ["arm64", "x64"])
    func dotnet(_ arch: String) throws {
        let hash = String(repeating: "A", count: 128)
        let path = "https://builds.dotnet.microsoft.com/dotnet/Sdk/10.0.100/dotnet-sdk-10.0.100-osx-\(arch).pkg"
        let feed = #"{"releases":[{"sdk":{"version":"10.0.100","files":[{"rid":"osx-\#(arch)","url":"\#(path)","hash":"\#(hash)"}]}}]}"#
        let pkg = try DeveloperSDK.dotnetPackage(Data(feed.utf8), arch: arch)
        #expect(pkg.url.absoluteString == path)
        #expect(pkg.checksum == hash.lowercased())
        let bad = feed.replacingOccurrences(of: "builds.dotnet.microsoft.com", with: "example.invalid")
        #expect(throws: Error.self) { try DeveloperSDK.dotnetPackage(Data(bad.utf8), arch: arch) }
        #expect(throws: Error.self) { try DeveloperSDK.dotnetPackage(Data(feed.utf8), arch: "linux") }
    }

    @Test func go() throws {
        let hash = String(repeating: "b", count: 64)
        let feed = #"[{"version":"go1.25","stable":true,"files":[{"filename":"go1.25.darwin-arm64.pkg","sha256":"\#(hash)"}]}]"#
        let package = try DeveloperSDK.goPackage(Data(feed.utf8), arch: "arm64")
        #expect(package.url.host == "go.dev")
        #expect(throws: Error.self) { try DeveloperSDK.goPackage(Data(feed.utf8), arch: "amd64") }
    }

    @Test func verifyDownload() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data(repeating: 3, count: 1_048_580)
        let hashes = [Array(SHA256.hash(data: data)), Array(SHA512.hash(data: data))]
        for bytes in hashes {
            let hash = bytes.map { String(format: "%02x", $0) }.joined()
            let pkg = try DeveloperSDK.Package(URL(string: "https://example.invalid/test.pkg")!, hash, "1", length: hash.count)
            try data.write(to: file)
            try pkg.verify(file)
            try data.dropLast().write(to: file)
            #expect(throws: Error.self) { try pkg.verify(file) }
        }
    }

    @Test func managerInstallation() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appending(path: "cmdline-tools/bin/sdkmanager")
        try files.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: source)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", "fixture.zip", "cmdline-tools"], in: root)
        try #require(zip.status == 0)
        let sdk = root.appending(path: "Android SDK")
        let archive = root.appending(path: "fixture.zip")
        try await DeveloperSDK.installManager(archive, root: sdk.path)
        let manager = InspectionSDK(environment: ["ANDROID_HOME": sdk.path], home: root.path).manager
        #expect(manager?.root == sdk.path)
        await #expect(throws: Error.self) { try await DeveloperSDK.installManager(archive, root: sdk.path) }
        #expect(try Data(contentsOf: sdk.appending(path: "cmdline-tools/latest/bin/sdkmanager")) == Data("fixture".utf8))
    }
}
