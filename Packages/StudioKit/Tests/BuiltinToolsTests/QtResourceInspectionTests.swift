import Foundation
import Testing
@testable import BuiltinTools

struct QtResourceInspectionTests {
    private func archive(_ version: UInt32, child: UInt32 = 1, bytes: UInt32 = 3) -> Data {
        var data = Data("qres".utf8)
        func word<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        let start: UInt32 = version == 3 ? 24 : 20
        word(version)
        word(start + 15)
        word(start)
        word(start + 7)
        if version == 3 { word(UInt32(0)) }
        word(bytes)
        data.append(contentsOf: [1, 2, 3])
        word(UInt16(1))
        word(UInt32(97))
        word(UInt16(97))
        word(UInt32(0))
        word(UInt16(2))
        word(UInt32(1))
        word(child)
        if version > 1 { word(UInt64(0)) }
        word(UInt32(0))
        word(UInt16(0))
        word(UInt16(0))
        word(UInt16(1))
        word(UInt32(0))
        if version > 1 { word(UInt64(0)) }
        return data
    }

    @Test(arguments: ["exe", "x86_64", "arm64"])
    func embeddedArchive(ext: String) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        let prefix = Data("MZqres".utf8) + archive(1, child: 0)
        let body = archive(3)
        var host = prefix + body + Data(count: 150_000)
        try host.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.format == "Qt RCC")
        #expect(report.incomplete)
        #expect(report.groups.first?.rows.contains("archiveOffset = \(prefix.count)") == true)
        #expect(report.groups.first?.rows.contains("archiveBytes = \(body.count)") == true)
        let member = try #require(report.assetRegions.first)
        let bytes = try await member.contents()
        #expect(bytes == Data([1, 2, 3]))
        host[prefix.count + 28] ^= 1
        try host.write(to: url)
        await #expect(throws: CocoaError.self) { try await member.contents() }
        for invalid in [prefix + body.dropLast(), prefix + archive(1, bytes: 4),
                        Data(String(repeating: "qres", count: 32).utf8) + body] {
            try invalid.write(to: url)
            await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
        }
    }

    @Test func zstandardExport() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".rcc")
        defer { try? FileManager.default.removeItem(at: url) }
        let payload = try #require(Data(base64Encoded: "KLUv/SQSkQAAc3R1ZGlvIHF0IHJlc291cmNlfvroIA=="))
        var data = archive(3, bytes: UInt32(payload.count))
        let tree = 28 + payload.count + 8
        data[11] = UInt8(tree)
        data[19] = UInt8(tree - 8)
        data[23] = 4
        data.replaceSubrange(28..<31, with: payload)
        data[tree + 22 + 5] = 4
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let stored = try #require(report.assetRegions.first)
        let bytes = try await stored.contents()
        #expect(bytes == payload)
        guard QtResourceInspection.zstdExecutable != nil else {
            #expect(report.incomplete)
            #expect(report.assetRegions.count == 1)
            #expect(report.groups.last?.rows.first?.contains("zstdUnavailable") == true)
            return
        }
        try #require(report.assetRegions.count == 2)
        let decoded = try await report.assetRegions[1].contents()
        #expect(decoded == Data("studio qt resource".utf8))
        data[28 + payload.count - 1] ^= 1
        try data.write(to: url)
        await #expect(throws: CocoaError.self) { try await report.assetRegions[1].contents() }
        let corrupt = try await ArtifactInspection.inspect(url)
        let region = try #require(corrupt.assetRegions.last)
        await #expect(throws: CocoaError.self) { try await region.contents() }
    }

    @Test func compressedExport() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".rcc")
        defer { try? FileManager.default.removeItem(at: url) }
        let payload = Data([0, 0, 0, 3, 120, 156, 75, 76, 74, 6, 0, 2, 77, 1, 39])
        var data = archive(1, bytes: UInt32(payload.count))
        data[11] = 47
        data[19] = 39
        data.replaceSubrange(24..<27, with: payload)
        data[47 + 14 + 5] = 1
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        try #require(report.assetRegions.count == 2)
        let stored = try await report.assetRegions[0].contents()
        let decoded = try await report.assetRegions[1].contents()
        #expect(stored == payload)
        #expect(decoded == Data("abc".utf8))
        data[38] ^= 1
        try data.write(to: url)
        await #expect(throws: CocoaError.self) { try await report.assetRegions[1].contents() }
        for bad in [Data(payload.dropLast()), payload + Data([0]), Data([255, 255, 255, 255]),
                    Data([0, 0, 0, 4]) + payload.dropFirst(4)] {
            #expect(throws: CocoaError.self) { try QtResourceInspection.inflateResource(bad) }
        }
    }

    @Test(arguments: [UInt32(1), 2, 3])
    func resource(version: UInt32) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".rcc")
        defer { try? FileManager.default.removeItem(at: url) }
        try archive(version).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(!report.incomplete)
        let member = try #require(report.assetRegions.first)
        #expect(member.label.contains(":/a"))
        let bytes = try await member.contents()
        #expect(bytes == Data([1, 2, 3]))
        for data in [archive(version, child: 0), archive(version, child: 2), archive(version, bytes: 4),
                     Data(archive(version).dropLast())] {
            try data.write(to: url)
            await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
        }
    }
}
