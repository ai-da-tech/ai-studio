import Foundation
import Testing
@testable import BuiltinTools

struct GodotPackInspectionTests {
    private func pack(_ version: UInt32, flags: UInt32 = 0, attributes: UInt32 = 0,
                      offset: UInt64? = nil, length: UInt64 = 3) -> Data {
        var data = Data("GDPC".utf8)
        func word<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        word(version)
        for component: UInt32 in [4, 5, 1] { word(component) }
        if version >= 2 {
            word(flags)
            word(UInt64(160))
        }
        if version >= 3 {
            word(UInt64(176))
            data.append(Data(count: 160 - data.count))
            data.append(contentsOf: [1, 2, 3])
            data.append(Data(count: 13))
        } else {
            data.append(Data(count: 64))
        }
        word(UInt32(1))
        word(UInt32(8))
        data.append(contentsOf: "res://a\0".utf8)
        word(offset ?? (version == 1 ? 160 : 0))
        word(length)
        data.append(Data(count: 16))
        if version >= 2 { word(attributes) }
        if version <= 2 {
            data.append(Data(count: 160 - data.count))
            data.append(contentsOf: [1, 2, 3])
        }
        return data
    }

    private func inspect(_ data: Data) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".pck")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try await ArtifactInspection.inspect(url)
    }

    @Test(arguments: [UInt32(1), 2, 3, 4])
    func versions(version: UInt32) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".pck")
        defer { try? FileManager.default.removeItem(at: url) }
        try pack(version).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.format == "Godot PCK")
        #expect(!report.incomplete)
        let member = try #require(report.assetRegions.first)
        let bytes = try await member.contents()
        #expect(bytes == Data([1, 2, 3]))
        #expect(report.groups.last?.rows.first?.contains("res://a") == true)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(saved.assetRegions.isEmpty)
    }

    private func embedded(_ body: Data, length: UInt64? = nil) -> Data {
        var data = Data(repeating: 0x41, count: 64) + body
        withUnsafeBytes(of: (length ?? UInt64(body.count)).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: "GDPC".utf8)
        return data
    }

    @Test func embeddedOffsets() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".exe")
        defer { try? FileManager.default.removeItem(at: url) }
        for body in [pack(1, offset: 224), pack(2, offset: 64), pack(2, flags: 2), pack(3), pack(4)] {
            try embedded(body).write(to: url)
            let report = try await ArtifactInspection.inspect(url)
            #expect(report.groups.first?.rows.contains("packOffset = 64") == true)
            let member = try #require(report.assetRegions.first)
            let bytes = try await member.contents()
            #expect(bytes == Data([1, 2, 3]))
        }
    }

    @Test func elfSectionBounds() async throws {
        let body = pack(3)
        var data = Data(count: 264)
        data.replaceSubrange(0..<7, with: [127, 69, 76, 70, 2, 1, 1])
        data[40] = 64
        data[58] = 64
        data[60] = 3
        data[62] = 1
        data[132] = 3
        data[153] = 1
        data[160] = 5
        data[192] = 1
        data[196] = 1
        data[216] = 8
        data[217] = 1
        data[224] = UInt8(body.count)
        data.replaceSubrange(257..<260, with: "pck".utf8)
        data.append(body)
        let report = try await inspect(data)
        #expect(report.groups.first?.rows.contains("packOffset = 264") == true)
        data[231] = 255
        await #expect(throws: CocoaError.self) { try await inspect(data) }
        data[231] = 0
        data[159] = 255
        await #expect(throws: CocoaError.self) { try await inspect(data) }
    }

    @Test func peSectionBounds() async throws {
        let body = pack(2, flags: 2)
        var data = Data(count: 135)
        data.replaceSubrange(0..<2, with: "MZ".utf8)
        data[60] = 64
        data[64] = 80
        data[65] = 69
        data[70] = 1
        data.replaceSubrange(88..<91, with: "pck".utf8)
        data[104] = UInt8(body.count + 7)
        data[108] = 128
        data.append(body)
        data.append(Data(count: 32))
        let report = try await inspect(data)
        let member = try #require(report.assetRegions.first)
        #expect(member.label.contains("res://a"))
        data[104] -= 1
        await #expect(throws: CocoaError.self) { try await inspect(data) }
        data[108] = 100
        await #expect(throws: CocoaError.self) { try await inspect(data) }
    }

    @Test func invalidEmbeddedRanges() async {
        var badDirectory = pack(3)
        badDirectory.replaceSubrange(32..<40, with: Data(repeating: 255, count: 8))
        for data in [embedded(pack(2), length: .max), embedded(pack(1, offset: 8)),
                     embedded(pack(2, flags: 2, length: 4)), embedded(badDirectory),
                     Data(embedded(pack(3)).dropLast())] {
            await #expect(throws: CocoaError.self) { try await inspect(data) }
        }
    }

    @Test func unsupportedStorage() async throws {
        for data in [pack(2, flags: 1), pack(4, flags: 4), pack(3, attributes: 1),
                     pack(3, attributes: 2), pack(4, attributes: 4)] {
            let report = try await inspect(data)
            #expect(report.incomplete)
            #expect(report.assetRegions.isEmpty)
        }
    }

    @Test func invalidRanges() async {
        for data in [pack(1, offset: 84), pack(2, offset: .max), pack(3, offset: 16),
                     pack(4, length: .max), Data(pack(3).dropLast())] {
            await #expect(throws: CocoaError.self) { try await inspect(data) }
        }
    }
}
