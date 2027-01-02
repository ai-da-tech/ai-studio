import Foundation
import Testing
@testable import BuiltinTools

struct AssetHeaderInspectionTests {
    private func inspect(_ ext: String, _ bytes: [UInt8]) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(saved.groupID(at: 0) == report.groupID(at: 0))
        #expect(saved.sourceName == url.lastPathComponent)
        return saved
    }

    @Test func images() async throws {
        let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                            0, 0, 1, 0, 0, 0, 0, 2, 8, 2, 0, 0, 0, 0, 0, 0, 0]
        let gif = Array("GIF89a".utf8) + [0, 1, 2, 0, 0, 0, 0]
        let jpeg: [UInt8] = [255, 216, 255, 224, 0, 3, 5, 255, 194, 0, 11, 8, 0, 2, 1, 0, 1, 1, 17, 0]
        for (ext, data) in [("png", png), ("gif", gif), ("jpg", jpeg)] {
            let report = try await inspect(ext, data)
            #expect(report.groups[0].rows.contains("width = 256"))
            #expect(report.groups[0].rows.contains("height = 2"))
            await #expect(throws: CocoaError.self) { try await inspect(ext, Array(data.dropLast())) }
        }
    }

    @Test func audio() async throws {
        var wav = Array("RIFF".utf8) + [48, 0, 0, 0] + Array("WAVEJUNK".utf8)
        wav += [1, 0, 0, 0, 7, 0] + Array("fmt ".utf8)
        wav += [16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xbb, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0]
        wav += Array("data".utf8) + [2, 0, 0, 0, 0, 0]
        let wave = try await inspect("wav", wav)
        #expect(wave.groups[0].rows.contains("dataOffset = 54"))
        #expect(wave.groups[0].rows.contains("sampleRate = 48000"))
        let shortWave = Array(wav.dropLast())
        await #expect(throws: CocoaError.self) { try await inspect("wav", shortWave) }
        var flac = Array("fLaC".utf8) + [128, 0, 0, 34] + Array(repeating: UInt8(0), count: 34)
        flac[18...25] = [0x0b, 0xb8, 0x02, 0xf1, 0, 0, 0, 1]
        let report = try await inspect("flac", flac)
        for row in ["sampleRate = 48000", "channels = 2", "bitsPerSample = 16", "totalSamples = 4294967297"] {
            #expect(report.groups[0].rows.contains(row))
        }
    }

    @Test func cartridgeHeaders() async throws {
        var gb = [UInt8](repeating: 0, count: 32768)
        gb[0x104...0x107] = [0xce, 0xed, 0x66, 0x66]
        gb[0x14d] = 231
        gb[0x14e] = 3
        gb[0x14f] = 110
        let valid = try await inspect("gb", gb)
        #expect(!valid.incomplete)
        #expect(valid.groups[0].rows.contains("globalChecksumValid = true"))
        gb[0x143] = 128
        let changed = try await inspect("gbc", gb)
        #expect(changed.incomplete && changed.format == "Game Boy Color")
        var gba = [UInt8](repeating: 0, count: 192)
        gba[0...3] = [253, 255, 255, 234]
        gba[0xb2] = 0x96
        gba[0xbd] = 81
        let advance = try await inspect("gba", gba)
        #expect(!advance.incomplete)
        #expect(advance.groups[0].rows.contains("entryOffset = -4"))
        var ds = [UInt8](repeating: 0, count: 520)
        ds[33] = 2
        ds[44] = 4
        ds[48] = 4
        ds[49] = 2
        ds[60] = 4
        let dual = try await inspect("nds", ds)
        #expect(dual.groups[0].rows.contains("arm7Offset = 516"))
        let shortDS = Array(ds.dropLast())
        await #expect(throws: CocoaError.self) { try await inspect("nds", shortDS) }
        var sega = [UInt8](repeating: 0, count: 512)
        sega[256...259] = [83, 69, 71, 65]
        sega[400...403] = [255, 255, 255, 255]
        sega[420...423] = [255, 0, 2, 3]
        sega[398...399] = [0, 1]
        sega += [255, 255, 0, 2]
        let genesis = try await inspect("gen", sega)
        #expect(genesis.groups[0].rows.contains("checksumValid = true"))
        #expect(genesis.groups[0].rows.contains("romEndBus = 515"))
        #expect(genesis.format == "Sega Mega Drive")
    }

    @Test func byteOrders() async throws {
        var header = [UInt8](repeating: 0, count: 64)
        header[0...3] = [128, 55, 18, 64]
        header[32...35] = [65, 66, 67, 68]
        for (ext, unit) in [("z64", 1), ("v64", 2), ("n64", 4)] {
            let bytes = header.indices.map { header[$0 ^ (unit - 1)] }
            let report = try await inspect(ext, bytes)
            #expect(report.groups[0].rows.contains("title = \"ABCD\""))
        }
    }

    @Test func bounds() async throws {
        for ext in AssetHeaderInspection.extensions {
            await #expect(throws: CocoaError.self) { try await inspect(ext, [0, 0, 0]) }
        }
        let segment: [UInt8] = [255, 225, 255, 255] + Array(repeating: 0, count: 65533)
        let jpeg: [UInt8] = [255, 216] + Array(repeating: segment, count: 16).flatMap { $0 }
        let report = try await inspect("jpeg", jpeg)
        #expect(report.incomplete)
    }
}
