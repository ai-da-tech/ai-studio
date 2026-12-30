import Foundation
import Testing
@testable import BuiltinTools

@Suite struct DeviceInspectorTests {
    @Test func ipaRequiresOneApplication() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let archive = root.appendingPathComponent("Test.ipa")
        for name in ["First App", "Second"] {
            try manager.createDirectory(at: root.appendingPathComponent("Payload/\(name).app"), withIntermediateDirectories: true)
            let zip = try await ProcessRunner.run("/usr/bin/zip", ["-qr", archive.path, "Payload"], in: root)
            try #require(zip.status == 0)
            let destination = root.appendingPathComponent(name)
            if name == "First App" {
                let app = try await DeviceInspector.unpackIPA(archive, into: destination)
                #expect(app.lastPathComponent == "First App.app")
            } else {
                await #expect(throws: CocoaError.self) {
                    try await DeviceInspector.unpackIPA(archive, into: destination)
                }
            }
        }
    }

    @Test func paths() throws {
        #expect(try DeviceInspector.relative("/Documents//test file/") == "Documents/test file")
        #expect(throws: CocoaError.self) { try DeviceInspector.relative("Documents/../Library") }
        #expect(throws: CocoaError.self) { try DeviceInspector.relative("a\0b") }
        #expect(DeviceInspector.shellPath("/a'b $HOME") == "'/a'\\''b $HOME'")
    }

    @Test func refusesLinksOutsideContainer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.deletingLastPathComponent())
        #expect(throws: CocoaError.self) { try DeviceInspector.confined("link/file", to: root) }
        #expect(try DeviceInspector.confined("Documents/test", to: root).lastPathComponent == "test")
    }
}
