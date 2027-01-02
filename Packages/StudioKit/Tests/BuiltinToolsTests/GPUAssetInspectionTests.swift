import CryptoKit
import Foundation
import Testing
@testable import BuiltinTools

struct GPUAssetInspectionTests {
    @Test(arguments: ["dds", "glb", "ktx", "ktx2"])
    func inventory(ext: String) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = Data()
        func word(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        switch ext {
        case "glb":
            bytes.append(contentsOf: "glTF".utf8)
            word(2)
            word(24)
            word(4)
            bytes.append(contentsOf: "JSON{}  ".utf8)
        case "dds":
            bytes.append(contentsOf: "DDS ".utf8)
            word(124)
            word(0x1007)
            word(1)
            word(1)
            bytes.append(Data(count: 56))
            word(32)
            word(4)
            bytes.append(contentsOf: "DX10".utf8)
            bytes.append(Data(count: 40))
            for value: UInt32 in [28, 3, 0, 1, 0, 0] { word(value) }
        default:
            bytes.append(0xab)
            bytes.append(contentsOf: (ext == "ktx" ? "KTX 11" : "KTX 20").utf8)
            bytes.append(contentsOf: [0xbb, 13, 10, 26, 10])
            if ext == "ktx" {
                for value: UInt32 in [0x04030201, 5121, 1, 6408, 32856, 6408, 1, 1, 0, 0, 1, 1, 0, 4, 0] { word(value) }
            } else {
                for value: UInt32 in [37, 1, 1, 1, 0, 0, 1, 1, 0, 104, 4, 0, 0, 0, 0, 0, 0, 108, 0, 4, 0, 4, 0, 4, 0] {
                    word(value)
                }
            }
        }
        try bytes.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.format == ext.uppercased())
        #expect(!report.incomplete)
        #expect(!report.groups.contains { $0.key == "textureWarnings" })
        if let width = ["dds": 16, "ktx": 36, "ktx2": 20][ext] {
            var wider = bytes
            wider[width] = 2
            try wider.write(to: url)
            let mismatch = try await ArtifactInspection.inspect(url)
            let warnings = try #require(mismatch.groups.first { $0.key == "textureWarnings" })
            #expect(warnings.rows.first?.hasSuffix("bytes=4 minimumBytes=8") == true)
            #expect(mismatch.assetRegions.count == report.assetRegions.count)
            if ext == "dds" {
                wider[10] = 2
                wider[28] = 2
                wider.append(Data(count: 4))
                try wider.write(to: url)
                let mip = try await ArtifactInspection.inspect(url)
                #expect(mip.groups.last?.rows == ["payload bytes=8 minimumBytes=12"])
                wider[128] = 71
                wider[16] = 5
                try wider.write(to: url)
                let compressed = try await ArtifactInspection.inspect(url)
                #expect(compressed.groups.last?.rows == ["payload bytes=8 minimumBytes=24"])
            }
            if ext == "ktx2" {
                wider[96] = 8
                try wider.write(to: url)
                let inconsistent = try await ArtifactInspection.inspect(url)
                #expect(inconsistent.groups.last?.rows.first == "level=0 storedBytes=4 unpackedBytes=8")
            }
            try bytes.write(to: url)
        }
        let regions = try #require(report.groups.first { $0.key == "regions" })
        let hashes = try #require(report.groups.first { $0.key == "regionSHA256" })
        #expect(hashes.rows.count == regions.rows.count)
        let last = try #require(regions.rows.last)
        #expect(last.hasSuffix("bytes=4"))
        let digest = SHA256.hash(data: bytes.suffix(4)).map { String(format: "%02x", $0) }.joined()
        #expect(hashes.rows.last == last + " sha256=" + digest)
        if ext == "ktx" {
            #expect(hashes.rows.first?.hasSuffix("sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") == true)
        }
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(saved.groups.last?.rows == report.groups.last?.rows)
        #expect(saved.assetRegions.isEmpty)
        let region = try #require(report.assetRegions.last)
        #expect(region.label == last)
        let destination = url.appendingPathExtension("bin")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await region.export(to: destination)
        let exported = try Data(contentsOf: destination)
        #expect(exported == bytes.suffix(4))
        await #expect(throws: CocoaError.self) { try await region.export(to: url) }
        var modified = bytes
        modified[modified.count - 1] ^= 1
        try modified.write(to: url)
        await #expect(throws: CocoaError.self) { try await region.export(to: destination) }
        let unchanged = try Data(contentsOf: destination)
        #expect(unchanged == exported)
        if ext == "dds" {
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 148 + 64 * 1024 * 1024 + 1)
            try file.close()
            let large = try await ArtifactInspection.inspect(url)
            #expect(large.incomplete)
            #expect(large.assetRegions.isEmpty)
            #expect(large.groups.last?.rows.last?.hasSuffix("sha256=skipped(byteLimit)") == true)
        }
        try Data(bytes.dropLast(4)).write(to: url)
        await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
        if ext == "ktx2" {
            bytes[80] = 104
            try bytes.write(to: url)
            await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
        }
    }
}
