import Foundation
import Testing
@testable import BuiltinTools

struct AnvilInspectionTests {
    private func region() -> Data {
        var data = Data(count: 3 * 4096)
        data[132..<136] = Data([0, 0, 2, 1]) // slot 33, relative coordinates (1, 1)
        data[4096 + 132] = 0x60
        data[8192..<8200] = Data([0, 0, 0, 4, 3, 10, 0, 0])
        return data
    }

    private func inspect(_ data: Data) throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mca")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try AnvilInspection.inspect(file, source: url)
    }

    @Test(arguments: ["mca", "mcr"])
    func storedBytes(ext: String) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        var data = region()
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.format == (ext == "mca" ? "Anvil" : "McRegion"))
        #expect(!report.incomplete)
        let member = try #require(report.assetRegions.first)
        #expect(member.label.hasPrefix("chunks/1.1.nbt "))
        #expect(member.suggestedFilename == "1.1.nbt")
        let destination = url.appendingPathExtension("nbt")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await member.export(to: destination)
        let bytes = try Data(contentsOf: destination)
        #expect(bytes == Data([10, 0, 0]))
        let restored = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(restored.assetRegions.isEmpty)
        data[8197] = 11
        try data.write(to: url)
        await #expect(throws: CocoaError.self) { try await member.contents() }
    }

    @Test func locationValidation() throws {
        #expect(throws: CocoaError.self) { try inspect(Data(count: 8192)) }
        var data = region()
        data[0..<4] = Data([0, 0, 2, 1])
        #expect(throws: CocoaError.self) { try inspect(data) }
        data[2] = 3
        #expect(throws: CocoaError.self) { try inspect(data) }
        data[4096] = 0x60
        let partial = try inspect(data)
        #expect(partial.incomplete)
        #expect(partial.assetRegions.count == 1)
        #expect(partial.groups.last?.rows == ["0.0 truncated"])
    }

    @Test func coverage() throws {
        var data = region()
        data[8196] = 0x82
        let external = try inspect(data)
        #expect(external.assetRegions.isEmpty)
        #expect(external.groups.last?.rows == ["1.1 external"])
        data[8196] = 42
        data[8200] = 1
        data.append(Data(count: 4096))
        let unknown = try inspect(data)
        #expect(unknown.assetRegions.first?.label.hasPrefix("chunks/1.1.bin ") == true)
        #expect(unknown.groups.last?.rows == ["1.1 unknownCompression=42", "1.1 nonzeroPadding", "unallocatedSectors"])
        data[8194] = 16
        let oversized = try inspect(data)
        #expect(oversized.assetRegions.isEmpty)
        #expect(oversized.incomplete)
    }
}
