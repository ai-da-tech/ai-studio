import Foundation
import Testing
import zlib
@testable import BuiltinTools

struct MediaInventoryTests {
    private func inspect(_ ext: String, _ bytes: [UInt8]) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(saved.assetRegions.isEmpty)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.assetRegions.isEmpty)
        #expect(remote.incomplete == report.incomplete)
        for copy in [saved, remote] {
            #expect(copy.sourceName == url.lastPathComponent)
            #expect(copy.scope == report.scope)
            #expect(copy.limitations == report.limitations)
        }
        let ids = report.groups.indices.map { report.groupID(at: $0) }
        #expect(saved.groups.indices.map { saved.groupID(at: $0) } == ids)
        #expect(remote.groups.indices.map { remote.groupID(at: $0) } == ids)
        for region in report.assetRegions {
            let contents = try await region.contents()
            #expect(!contents.isEmpty)
        }
        return report
    }

    private func le(_ value: Int) -> [UInt8] {
        withUnsafeBytes(of: UInt32(value).littleEndian) { Array($0) }
    }

    @Test func vulkan() async throws {
        var header = le(32) + le(1) + le(99) + le(20)
        header += Array(0...15)
        let empty = try await inspect("vkcache", header)
        #expect(empty.assetRegions.count == 1 && !empty.incomplete)
        let full = try await inspect("pipelinecache", header + [97, 98, 99])
        #expect(full.assetRegions.count == 2)
        #expect(full.groups[2].rows.last?.hasSuffix("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") == true)
        let short = Array(header.dropLast())
        await #expect(throws: CocoaError.self) { try await inspect("vkcache", short) }
    }

    @Test func oversizedOpaqueRegionIsNotExportable() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vkcache")
        defer { try? FileManager.default.removeItem(at: url) }
        let header = le(32) + le(1) + [UInt8](repeating: 0, count: 24)
        try Data(header).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)
        try handle.close()
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.incomplete)
        #expect(report.assetRegions.count == 1)
        #expect(report.assetRegions.first?.label.hasPrefix("header.bin") == true)
        #expect(report.groups[2].rows.last?.hasSuffix("sha256=skipped(byteLimit)") == true)
    }

    @Test func changedRegionRefusesExport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vkcache")
        defer { try? FileManager.default.removeItem(at: url) }
        let header = le(32) + le(1) + [UInt8](repeating: 0, count: 24)
        try Data(header + [1]).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let region = try #require(report.assetRegions.last)
        try Data(header + [2]).write(to: url)
        await #expect(throws: CocoaError.self) { try await region.contents() }
    }

    @Test func riffPadding() async throws {
        var form = Array("WAVEJUNK".utf8) + le(1) + [9, 0]
        form += Array("fmt ".utf8) + le(18) + [0x66, 1, 2, 0] + le(48000)
        form += [0, 0, 0, 0, 4, 0, 16, 0, 0, 0]
        form += Array("data".utf8) + le(3) + [1, 2, 3, 0]
        let bytes = Array("RIFF".utf8) + le(form.count) + form
        let full = try await inspect("xma2", bytes)
        #expect(!full.incomplete && full.assetRegions.count == 3)
        #expect(full.groups[0].rows.contains("sampleRate = 48000"))
        #expect(full.groups[1].rows.last?.hasSuffix("offset=56 bytes=3") == true)
        let short = try await inspect("xma", Array(bytes.dropLast(2)))
        #expect(short.incomplete && short.assetRegions.count == 2)
        let unpadded = try await inspect("xma", Array(bytes.dropLast()))
        #expect(unpadded.incomplete && unpadded.assetRegions.count == 3)
    }

    @Test func bink() async throws {
        let words = [60, 2, 4, 2, 640, 480, 30, 1, 16, 0, 0, 60, 64, 68, 0, 0]
        let bytes = Array("KB2j".utf8) + words.flatMap { le($0) }
        let full = try await inspect("bk2", bytes)
        #expect(!full.incomplete && full.assetRegions.count == 2)
        #expect(full.groups[1].rows.first == "frame-offsets.bin offset=48 bytes=12")
        let short = try await inspect("bk2", Array(bytes.prefix(56)))
        #expect(short.incomplete && short.assetRegions.isEmpty)
        var unknown = bytes
        unknown[36] = 4
        let limited = try await inspect("bk2", unknown)
        #expect(limited.incomplete && limited.assetRegions.isEmpty)
    }

    private func page(_ sequence: Int, _ flags: UInt8, _ body: [UInt8]) -> [UInt8] {
        var data = Array("OggS".utf8) + [0, flags] + [UInt8](repeating: 0, count: 8)
        data += le(42) + le(sequence) + le(0) + [1, UInt8(body.count)] + body
        var crc: UInt32 = 0
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80000000 == 0 ? 0 : 0x04c11db7) }
        }
        data.replaceSubrange(22..<26, with: le(Int(crc)))
        return data
    }

    @Test func opusPages() async throws {
        let head = Array("OpusHead".utf8) + [1, 2, 0, 0] + le(48000) + [255, 255, 0]
        let first = page(0, 2, head)
        let tags = Array("OpusTags".utf8) + le(245) + [UInt8](repeating: 65, count: 245) + le(0)
        let prefix = first + page(1, 0, Array(tags.prefix(255)))
        let suffix = Array(tags.dropFirst(255))
        let complete = try await inspect("opus", prefix + page(2, 1, suffix) + [7, 8])
        #expect(!complete.incomplete && complete.assetRegions.count == 4)
        #expect(complete.groups[0].rows.contains("outputGain = -1"))
        let gap = try await inspect("ogg", prefix + page(3, 1, suffix))
        #expect(gap.incomplete && gap.assetRegions.count == 3)
        let truncated = try await inspect("opus", first + page(1, 0, Array(tags.prefix(20))) + [1, 2])
        #expect(truncated.incomplete && truncated.assetRegions.count == 2)
        let bad = page(0, 2, Array(head.dropLast()) + [1])
        await #expect(throws: CocoaError.self) { try await inspect("opus", bad) }
    }

    @Test func nintendoDSInventory() async throws {
        var image = [UInt8](repeating: 0, count: 592)
        for (index, value) in [(32, 512), (44, 4), (48, 516), (60, 4),
                               (64, 520), (68, 11), (72, 532), (76, 16), (80, 548), (84, 32),
                               (520, 8), (532, 580), (536, 584), (540, 584), (544, 588),
                               (548, 42), (572, 1)] {
            image.replaceSubrange(index..<(index + 4), with: le(value))
        }
        image[526] = 1
        image[528...530] = [1, 65, 0]
        let report = try await inspect("nds", image)
        #expect(report.assetRegions.count == 4)
        #expect(report.groups[1].rows.contains { $0.contains("overlay cpu=arm9 id=42") && $0.contains("offset=584") })
        #expect(report.groups[1].rows.last == #"path="data/A" fileID=0 offset=580 bytes=4"#)
        image[528] = 127
        let fallback = try await inspect("nds", image)
        #expect(fallback.incomplete)
        #expect(fallback.groups[1].rows.last?.hasPrefix("fat/0.bin") == true)
        image.replaceSubrange(536..<540, with: le(593))
        let outside = try await inspect("nds", image)
        #expect(outside.assetRegions.count == 3)
    }

    @Test func playStationExtentAndStack() async throws {
        var header = [UInt8](repeating: 0, count: 2048)
        header.replaceSubrange(0..<8, with: "PS-X EXE".utf8)
        header.replaceSubrange(28..<32, with: le(2048))
        header.replaceSubrange(48..<52, with: le(0x801fff00))
        header.replaceSubrange(52..<56, with: le(0x7fe00100))
        header[76...78] = [65, 255, 66]
        let short = try await inspect("exe", header + [1, 2, 3, 4])
        #expect(short.incomplete && short.assetRegions.count == 2)
        #expect(short.groups[0].rows.contains("initialSP = 0"))
        #expect(short.groups[0].rows.contains(#"regionMarker = "A?B""#))
        #expect(short.groups[1].rows.last?.contains("bytes=4 ") == true)
        let complete = try await inspect("psx", header + Array(repeating: 0, count: 2048))
        #expect(!complete.incomplete)
        header[56] = 1
        let reserved = try await inspect("ps-exe", header + Array(repeating: 0, count: 2048))
        #expect(reserved.incomplete)
    }

    private func romfs(next: UInt8 = 0, length: UInt8 = 3) -> [UInt8] {
        var image = [UInt8](repeating: 0, count: 112)
        image.replaceSubrange(0..<8, with: "-rom1fs-".utf8)
        image[11] = 112
        image[16] = 86
        image[35] = 1
        image[39] = 64
        image[48] = 46
        image[67] = next | 2
        image[75] = length
        image[80] = 65
        image[96...98] = [97, 98, 99]
        for (start, end) in [(32, 64), (64, 96), (0, 112)] {
            var checksum: UInt32 = 0
            for index in stride(from: start, to: end, by: 4) {
                let word = image[index..<(index + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                checksum &-= word
            }
            image.replaceSubrange((start + 12)..<(start + 16), with: le(Int(checksum)).reversed())
        }
        return image
    }

    @Test func romfsLimits() async throws {
        let good = try await inspect("romfs", romfs())
        #expect(!good.incomplete && good.assetRegions.count == 1)
        #expect(good.groups[0].rows.contains("superblockChecksumValid = true"))
        let cycle = try await inspect("romfs", romfs(next: 64))
        #expect(cycle.incomplete && cycle.assetRegions.count == 1)
        let bad = try await inspect("romfs", romfs(length: 17))
        #expect(bad.incomplete && bad.assetRegions.isEmpty)
        var damaged = romfs()
        damaged[80] = 66
        let mismatch = try await inspect("romfs", damaged)
        #expect(mismatch.groups[0].rows.contains("invalidHeaderChecksums = 1"))
    }
}

extension MediaInventoryTests {
    @Test func linuxVolumes() async throws {
        var ext = [UInt8](repeating: 0, count: 4096)
        ext[1028] = 4
        ext[1044] = 1
        ext[1056] = 8
        ext[1080...1081] = [0x53, 0xef]
        ext.replaceSubrange(1144..<1160, with: "0123456789abcdef".utf8)
        let plain = try await inspect("ext2", ext)
        #expect(plain.groups[0].rows.contains(#"label = "0123456789abcdef""#))
        #expect(!plain.incomplete && plain.assetRegions.count == 1)
        ext[1116] = 4
        let journal = try await inspect("ext3", ext)
        #expect(journal.groups[0].rows.contains("journal = true"))
        ext[1120] = 0xc0
        ext[1360] = 1
        let large = try await inspect("ext4", ext)
        #expect(large.incomplete && large.groups[0].rows.contains("blocks = 4294967300"))
        ext[1363] = 255
        await #expect(throws: CocoaError.self) { try await inspect("ext4", ext) }
        var erofs = [UInt8](repeating: 0, count: 4096)
        erofs[1024...1027] = [0xe2, 0xe1, 0xf5, 0xe0]
        erofs[1036] = 12
        erofs[1060] = 1
        let image = try await inspect("erofs", erofs)
        #expect(!image.incomplete && image.assetRegions.count == 1)
        erofs[1037] = 255
        await #expect(throws: CocoaError.self) { try await inspect("erofs", erofs) }
        erofs[1036] = 255
        await #expect(throws: CocoaError.self) { try await inspect("erofs", erofs) }
    }
}

extension MediaInventoryTests {
    @Test func sqliteMainFile() async throws {
        var db = [UInt8](repeating: 0, count: 512)
        db[0..<16] = ArraySlice("SQLite format 3\0".utf8)
        db[16...23] = [2, 0, 1, 1, 0, 64, 32, 32]
        db[31] = 1
        let report = try await inspect("sqlite", db)
        #expect(!report.incomplete && report.assetRegions.count == 1)
        #expect(!report.groups.contains { $0.key == "warnings" })
        db[18] = 2
        let wal = try await inspect("sqlite", db)
        #expect(wal.groups.contains { $0.key == "warnings" } && !wal.groups.contains { $0.key == "textureWarnings" })
        db[18] = 1
        db[31] = 2
        let short = try await inspect("db", db)
        #expect(short.incomplete)
        db[27] = 1
        let stale = try await inspect("sqlite3", db)
        #expect(!stale.incomplete && stale.groups[0].rows.contains("pageCountValid = false"))
        db[16] = 3
        await #expect(throws: CocoaError.self) { try await inspect("db", db) }
    }
}

extension MediaInventoryTests {
    @Test func packetHeaders() async throws {
        var file = le(0xa1b2c3d4) + [2, 0, 4, 0]
        file += le(0) + le(0) + le(64) + le(1)
        file += le(10) + le(32) + le(4) + le(8)
        file += Array("hide".utf8)
        let report = try await inspect("pcap", file)
        #expect(report.groups[0].rows.contains("shortened = 1"))
        #expect(report.groups[2].rows.first?.contains("seconds=10 us=32") == true)
        #expect(!report.groups.flatMap(\.rows).joined().contains("hide"))
        file.removeLast()
        await #expect(throws: CocoaError.self) { try await inspect("pcap", file) }
        var big = [UInt8]([0xa1, 0xb2, 0x3c, 0x4d, 0, 2, 0, 4])
        big += Array(repeating: 0, count: 8)
        big += [0, 0, 0, 64, 0, 0, 0, 1]
        big += Array(repeating: 0, count: 16)
        let nano = try await inspect("pcap", big)
        #expect(nano.groups[2].rows.first?.contains("ns=0") == true)
    }

    @Test func captureSections() async throws {
        let section = [0x0a0d0d0a, 28, 0x1a2b3c4d, 1, 0xffffffff, 0xffffffff, 28]
        let device = [1, 20, 1, 64, 20]
        let packet = [6, 36, 0, 1, 2, 3, 5, 0, 36]
        let simple = [3, 20, 4, 0, 20]
        let first = (section + device + packet).flatMap(le)
        let second = [0x0a0d0d0a, 28, 0x1a2b3c4d, 65536, 0xffffffff, 0xffffffff, 28]
        let other = (second + [1, 20, 65536, 64, 20] + simple).flatMap { le($0).reversed() }
        let report = try await inspect("pcapng", first + other)
        #expect(report.groups[1].rows == ["link=1 packets=2"])
        #expect(report.groups[2].rows[0].contains("ticks=4294967298"))
        #expect(report.groups[2].rows[1].contains("timestamp=absent"))
        let missing = first + (section + simple).flatMap(le)
        await #expect(throws: CocoaError.self) { try await inspect("pcapng", missing) }
        var damaged = first
        damaged[damaged.count - 1] = 1
        await #expect(throws: CocoaError.self) { try await inspect("pcapng", damaged) }
    }
}

extension MediaInventoryTests {
    @Test func auditRedaction() async throws {
        let event = #"{"apiVersion":"audit.k8s.io/v1","kind":"Event","stage":"ResponseComplete","verb":"get","stageTimestamp":"2026-01-01T00:00:00.123456Z","responseStatus":{"code":200,"message":"private"},"user":{"username":"private"},"requestURI":"/private","requestObject":{"token":"private"}}"#
        let report = try await inspect("jsonl", Array(("bad\n" + event).utf8))
        #expect(report.incomplete)
        let rows = report.groups.flatMap(\.rows).joined()
        #expect(rows.contains("line=2 stage=ResponseComplete verb=get status=200 epochSeconds=1767225600"))
        #expect(!rows.contains("private"))
        await #expect(throws: CocoaError.self) { try await inspect("ndjson", Array("{}".utf8)) }
    }

    @Test func signalInventory() async throws {
        let header = """
        $timescale 10 ns $end
        $scope module top $end
        $var wire 1 ! clk $end
        $var wire 1 ! alias $end
        $var wire 4 % data [3:0] $end
        $upscope $end
        $enddefinitions $end
        #0 $dumpvars 0! bxxxx % $end
        #10 1! b0010 %
        """
        let report = try await inspect("vcd", Array(header.utf8))
        #expect(report.groups[0].rows.contains("assignments = 4"))
        #expect(report.groups[1].rows.count == 3)
        #expect(report.groups[1].rows.allSatisfy { $0.contains("assignments=2") })
        for bad in ["#9", "b11111 %", "0?", "$dumpvars"] {
            let bytes = Array((header + " " + bad).utf8)
            await #expect(throws: CocoaError.self) { try await inspect("vcd", bytes) }
        }
    }
}

extension MediaInventoryTests {
    @Test func windowsEvents() async throws {
        var bytes = [UInt8](repeating: 0, count: 4096 + 65536)
        bytes[0..<8] = ArraySlice("ElfFile\0".utf8)
        bytes[32] = 128
        bytes[38] = 3
        bytes[41] = 16
        bytes[42] = 1
        bytes[4096..<4104] = ArraySlice("ElfChnk\0".utf8)
        bytes[4136] = 128
        bytes[4144..<4148] = ArraySlice(le(544))
        bytes[4608] = 42
        bytes[4609] = 42
        bytes[4612] = 32
        bytes[4616] = 7
        bytes[4636] = 32
        let log = try await inspect("evtx", bytes)
        #expect(log.groups[1].rows == ["offset=4608 id=7 filetime=0 bytes=32"])
        bytes[4636] = 0
        await #expect(throws: CocoaError.self) { try await inspect("evtx", bytes) }
        bytes[4615] = 255
        await #expect(throws: CocoaError.self) { try await inspect("evtx", bytes) }
    }
}

extension MediaInventoryTests {
    @Test func classicMacSections() async throws {
        var file = [UInt8](repeating: 0, count: 72)
        file[0..<12] = ArraySlice("Joy!peffpwpc".utf8)
        file[15] = 1
        file[33] = 1
        file[35] = 1
        file[51] = 4
        file[55] = 4
        file[59] = 4
        file[63] = 68
        let report = try await inspect("pef", file)
        #expect(report.assetRegions.count == 1)
        file[63] = 67
        await #expect(throws: CocoaError.self) { try await inspect("pef", file) }
        file[63] = 69
        await #expect(throws: CocoaError.self) { try await inspect("pef", file) }
    }

    @Test func luaHeaders() async throws {
        let magic: [UInt8] = [27, 76, 117, 97]
        let tail: [UInt8] = [25, 147, 13, 10, 26, 10]
        let layout: [UInt8] = [0, 1, 4, 8, 4, 8, 0]
        var marker = le(0x5678) + le(0)
        marker += withUnsafeBytes(of: Double(370.5).bitPattern.littleEndian) { Array($0) }
        let old = magic + [0x51] + layout
        let second = magic + [0x52] + layout + tail
        let third = magic + [0x53, 0] + tail + [4, 8, 4, 8, 8] + marker
        let fourth = magic + [0x54, 0] + tail + [4, 8, 8] + marker
        for header in [old, second, third, fourth] {
            let report = try await inspect("luac", header + [0])
            #expect(report.groups[0].rows.contains("byteOrder = little"))
            await #expect(throws: CocoaError.self) { try await inspect("luac", header) }
        }
        var invalid = fourth + [0]
        invalid[15] = 0
        await #expect(throws: CocoaError.self) { try await inspect("luac", invalid) }
    }
}

extension MediaInventoryTests {
    @Test func managedResources() async throws {
        var file = le(0xbeefcace) + le(1) + le(2) + [0, 0]
        file += le(2) + le(1) + le(0)
        file += [0, 0, 0, 0, 0, 0]
        file += le(177636) + le(0) + le(51)
        file += [2, 65, 0] + le(0) + [1, 0]
        let report = try await inspect("resources", file)
        #expect(report.groups[1].rows == ["\"A\" offset=51 typeCode=1"])
        file[44] = 3
        await #expect(throws: CocoaError.self) { try await inspect("resources", file) }
        file[44] = 2
        file[47] = 2
        await #expect(throws: CocoaError.self) { try await inspect("resources", file) }
    }
}

extension MediaInventoryTests {
    @Test func descriptorNames() async throws {
        func field(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            [tag * 8 + 2, UInt8(body.count)] + body
        }
        let member = field(1, Array("key".utf8)) + [24, 1, 32, 1, 40, 9] + field(7, Array("secret".utf8))
        let message = field(1, Array("Row".utf8)) + field(2, member)
        let file = field(1, Array("a.proto".utf8)) + field(4, message)
        let bytes = field(1, file)
        let report = try await inspect("protoset", bytes)
        #expect(report.groups[1].rows == ["id=0 file=\"a.proto\"", "id=1 parent=0 message=\"Row\"", "id=2 parent=1 field=\"key\" number=1 label=optional kind=string"])
        let truncated = Array(bytes.dropLast())
        await #expect(throws: CocoaError.self) { try await inspect("desc", truncated) }
        let overflow = [UInt8(10)] + Array(repeating: UInt8(255), count: 10)
        await #expect(throws: CocoaError.self) { try await inspect("desc", overflow) }
    }

    @Test func javaModuleDescriptors() async throws {
        var bytes: [UInt8] = [202, 254, 186, 190, 0, 0, 0, 53, 0, 19]
        for name in ["module-info", "Module", "demo", "java.base", "demo/api", "demo/api/Service",
                     "demo/Impl", "ModulePackages", "ModuleMainClass", "1.0", "demo"] {
            bytes += [1, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        }
        bytes += [7, 0, 1, 19, 0, 3, 19, 0, 4, 20, 0, 5, 7, 0, 6, 7, 0, 7, 20, 0, 11]
        bytes += [128, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3]
        let payload: [UInt8] = [
            0, 13, 0, 0, 0, 10, 0, 1, 0, 14, 128, 0, 0, 0,
            0, 1, 0, 15, 0, 0, 0, 1, 0, 14, 0, 1, 0, 18, 0, 0, 0, 0,
            0, 1, 0, 16, 0, 1, 0, 16, 0, 1, 0, 17
        ]
        bytes += [0, 2, 0, 0, 0, UInt8(payload.count)]
        let start = bytes.count
        bytes += payload
        bytes += [0, 8, 0, 0, 0, 6, 0, 2, 0, 15, 0, 18, 0, 9, 0, 0, 0, 2, 0, 17]
        let expected = ["module demo flags=0 version=1.0", "requires java.base flags=32768",
                        "exports demo/api flags=0", "  to java.base", "opens demo flags=0",
                        "uses demo/api/Service", "provides demo/api/Service", "  with demo/Impl",
                        "package demo/api", "package demo", "module main demo/Impl"]
        let standalone = try await inspect("class", bytes)
        #expect(Array(standalone.groups[0].rows.dropFirst(2)) == expected)
        var wrong = bytes
        wrong[start + 1] = 15
        await #expect(throws: CocoaError.self) { try await inspect("class", wrong) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(bytes).write(to: root.appending(path: "module-info.class"))
        let zip = try await ProcessRunner.run("/usr/bin/zip", ["-q", "demo.jar", "module-info.class"], in: root)
        try #require(zip.status == 0)
        let jar = try await ArtifactInspection.inspect(root.appending(path: "demo.jar"))
        #expect(jar.groups.first { $0.key == "jarModule" }?.rows == expected)
        #expect(jar.limitations == ["baseModuleDescriptorOnly"])

        let strings = Array("\0demo\0module-info\0class\0".utf8)
        let location: [UInt8] = [0, 8, 1, 24, 6, 32, 18, 57, UInt8(bytes.count >> 8), UInt8(bytes.count & 255), 0]
        let words = [0xcafedada, 65536, 0, 1, 1, location.count, strings.count, 0, 1]
        let index = words.flatMap(le) + location + strings
        let image = try await inspect("jimage", index + bytes)
        let moduleRows = try #require(image.groups.first { $0.key == "javaModules" }?.rows)
        #expect(moduleRows == ["slot=0 path=\"demo/module-info.class\""] + expected)
        // JDK 27 writes version 1.1 with a preview flags attribute (kind 8); version 1.0 rejects it.
        let preview = Array(location.dropLast()) + [64, 0, 0]
        var previewWords = words
        previewWords[1] = 65537
        previewWords[5] = preview.count
        let jdk27 = try await inspect("jimage", previewWords.flatMap(le) + preview + strings + bytes)
        #expect(jdk27.groups.first { $0.key == "javaModules" }?.rows == moduleRows)
        previewWords[1] = 65536
        await #expect(throws: CocoaError.self) { try await inspect("jimage", previewWords.flatMap(le) + preview + strings + bytes) }
        var compressed = location
        compressed.insert(contentsOf: [49, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)], at: 7)
        var compressedWords = words
        compressedWords[5] = compressed.count
        let compressedImage = compressedWords.flatMap(le) + compressed + strings + bytes
        let skipped = try await inspect("jimage", compressedImage)
        #expect(skipped.incomplete)
        #expect(skipped.groups[0].rows.contains("skippedModules = 1"))
        let pool = strings + Array("zip\0compact-cp\0".utf8)
        func resource(_ input: [UInt8], terminal: Bool, little: Bool) throws -> [UInt8] {
            var size = compressBound(uLong(input.count))
            var packed = [UInt8](repeating: 0, count: Int(size))
            let status = compress2(&packed, &size, input, uLong(input.count), Z_DEFAULT_COMPRESSION)
            try #require(status == Z_OK)
            func word(_ value: Int) -> [UInt8] { little ? le(value) : Array(le(value).reversed()) }
            func length(_ value: Int) -> [UInt8] { little ? word(value) + word(0) : word(0) + word(value) }
            var header = word(0xcafefafa) + length(Int(size)) + length(input.count)
            header += word(strings.count) + word(0xffffffff) + [terminal ? 1 : 0]
            return header + packed.prefix(Int(size))
        }
        func wrapped(_ data: [UInt8], little: Bool) -> [UInt8] {
            var entry = location
            entry.insert(contentsOf: [49, UInt8(data.count >> 8), UInt8(data.count & 255)], at: 7)
            var header = words
            header[5] = entry.count
            header[6] = pool.count
            let prefix = header.flatMap { little ? le($0) : Array(le($0).reversed()) }
            return prefix + entry + pool + data
        }
        for little in [true, false] {
            var compact = bytes
            compact.replaceSubrange(10..<24, with: [23, 0xa6])
            var encoded = Array(try resource(bytes, terminal: true, little: little).prefix(29))
            func word(_ n: Int) -> [UInt8] { little ? le(n) : Array(le(n).reversed()) }
            encoded.replaceSubrange(4..<12, with: little ? word(compact.count) + word(0) : word(0) + word(compact.count))
            encoded.replaceSubrange(20..<24, with: word(strings.count + 4))
            encoded += compact
            let restored = try await inspect("jimage", wrapped(encoded, little: little))
            #expect(restored.groups.first { $0.key == "javaModules" }?.rows == moduleRows)
            encoded[40] = 0xbf
            let broken = try await inspect("jimage", wrapped(encoded, little: little))
            #expect(broken.groups[0].rows.contains("skippedModules = 1"))
            let single = try resource(bytes, terminal: true, little: little)
            let double = try resource(single, terminal: false, little: little)
            let triple = try resource(double, terminal: false, little: little)
            let fourth = try resource(triple, terminal: false, little: little)
            let fifth = try resource(fourth, terminal: false, little: little)
            let overLimit = try await inspect("jimage", wrapped(fifth, little: little))
            #expect(overLimit.incomplete)
            #expect(overLimit.groups[0].rows.contains("skippedModules = 1"))
            #expect(!overLimit.groups.contains { $0.key == "javaModules" })
            for data in [single, double, fourth] {
                let decoded = try await inspect("jimage", wrapped(data, little: little))
                #expect(!decoded.incomplete)
                #expect(decoded.groups.last?.rows == moduleRows)
            }
            for offset in [0, 4, 12, 20, 28, single.count - 1] {
                var bad = single
                bad[offset] ^= 0x80
                let partial = try await inspect("jimage", wrapped(bad, little: little))
                #expect(partial.incomplete)
                #expect(partial.groups[0].rows.contains("skippedModules = 1"))
            }
        }
        var mismatch = index
        mismatch[36 + location.count + 1] = 88
        let partial = try await inspect("jimage", mismatch + bytes)
        #expect(partial.incomplete)
        #expect(partial.groups[0].rows.contains("skippedModules = 1"))
        #expect(!partial.groups.contains { $0.key == "javaModules" })
    }

    @Test func javaRuntimeImage() async throws {
        let strings = Array("\0java.base\0Foo\0class\0".utf8)
        let location: [UInt8] = [0, 8, 1, 24, 11, 32, 15, 56, 1, 0]
        let words = [0xcafedada, 65536, 0, 1, 1, location.count, strings.count, 0, 1]
        var file = words.flatMap(le) + location + strings + [42]
        let report = try await inspect("jimage", file)
        #expect(report.groups[1].rows.first?.contains("java.base/Foo.class") == true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let modules = folder.appendingPathComponent("modules")
        try Data(file).write(to: modules)
        let direct = try await ArtifactInspection.inspect(modules)
        #expect(direct.groups[1].rows == report.groups[1].rows)
        file.removeLast()
        await #expect(throws: CocoaError.self) { try await inspect("jimage", file) }
        file[32] = 255
        await #expect(throws: CocoaError.self) { try await inspect("jimage", file) }
    }
}

extension MediaInventoryTests {
    @Test func shortcutsNeverResolveTargets() async throws {
        var link = le(76) + [1, 20, 2, 0, 0, 0, 0, 0, 192, 0, 0, 0, 0, 0, 0, 70]
        link += le(0xa9) + Array(repeating: 0, count: 52)
        link += [2, 0, 0, 0]
        for string in ["..\\example", "secret"] {
            link += [UInt8(string.utf16.count), 0]
            link += Array(try #require(string.data(using: .utf16LittleEndian)))
        }
        link += le(8) + le(0xa0000001) + le(0)
        let report = try await inspect("lnk", link)
        #expect(report.groups[1].rows.first?.contains("example") == true)
        #expect(report.groups[1].rows.last == "argumentsBytes = 12")
        #expect(!report.groups.flatMap(\.rows).joined().contains("secret"))
        #expect(report.groups[2].rows.count == 1)
        link.removeLast()
        await #expect(throws: CocoaError.self) { try await inspect("lnk", link) }
        link[76] = 255
        await #expect(throws: CocoaError.self) { try await inspect("lnk", link) }
    }

    @Test func prefetchMetadata() async throws {
        var file = [UInt8](repeating: 0, count: 320)
        file[0] = 30
        file[4..<8] = ArraySlice("SCCA".utf8)
        file[12..<16] = ArraySlice(le(320))
        file[16] = 65
        file[128] = 1
        file[184] = 2
        let report = try await inspect("pf", file)
        #expect(report.groups[1].rows == ["slot=0 filetime=1", "slot=7 filetime=2"])
        let wrapper = Array("MAM".utf8) + [4] + le(320) + [42]
        let compressed = try await inspect("pf", wrapper)
        #expect(compressed.incomplete)
        file[100..<104] = ArraySlice(le(319))
        file[104] = 2
        await #expect(throws: CocoaError.self) { try await inspect("pf", file) }
    }
}

extension MediaInventoryTests {
    @Test func imageContainers() async throws {
        func der(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] { [tag, UInt8(body.count)] + body }
        let magic = der(22, Array("IM4P".utf8))
        let info = der(22, Array("test".utf8)) + der(22, [])
        let payload = der(48, magic + info + der(4, [1, 2, 3]))
        let bare = try await inspect("im4p", payload)
        #expect(bare.assetRegions.count == 1)
        let wrapped = der(48, der(22, Array("IMG4".utf8)) + payload)
        let image = try await inspect("img4", wrapped)
        #expect(image.groups[0].rows.contains("payloadBytes = 3"))
        var overrun = wrapped
        overrun[overrun.count - 4] = 4
        await #expect(throws: CocoaError.self) { try await inspect("img4", overrun) }
        await #expect(throws: CocoaError.self) { try await inspect("im4p", [48, 128, 0, 0]) }
    }

    @Test func amigaSegments() async throws {
        let header = [1011, 0, 2, 0, 1, 1, 2]
        let code = [1001, 1, 0, 1004, 1, 1, 0, 0, 1010]
        let bss = [1003, 2, 1010]
        let file = (header + code + bss).flatMap { le($0).reversed() }
        let report = try await inspect("hunk", file)
        #expect(!report.incomplete && report.assetRegions.count == 1)
        let truncated = Array(file.dropLast(4))
        await #expect(throws: CocoaError.self) { try await inspect("hunk", truncated) }
        let unknown = (header + [9999]).flatMap { le($0).reversed() }
        let partial = try await inspect("hunk", unknown)
        #expect(partial.incomplete)
    }
}

extension MediaInventoryTests {
    @Test func switchSegments() async throws {
        var nso = [UInt8](repeating: 0, count: 260)
        nso[0..<4] = ArraySlice("NSO0".utf8)
        nso[12] = 1
        nso[17] = 1
        nso[24] = 8
        nso[96] = 4
        let module = try await inspect("nso", nso)
        #expect(module.assetRegions.count == 1)
        nso[96] = 5
        await #expect(throws: CocoaError.self) { try await inspect("nso", nso) }
        var nro = [UInt8](repeating: 0, count: 160)
        nro[16..<20] = ArraySlice("NRO0".utf8)
        nro[24] = 144
        nro[36] = 128
        nro[40] = 128
        nro[44] = 16
        let executable = try await inspect("nro", nro)
        #expect(executable.assetRegions.count == 2)
        nro[40] = 120
        await #expect(throws: CocoaError.self) { try await inspect("nro", nro) }
    }

    @Test func unityTables() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("global-metadata.dat")
        var data = [0xfab11baf, 29, 32, 8, 40, 4, 44, 4, 0, 4, 0, 0].flatMap(le)
        try Data(data).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.assetRegions.count == 3)
        data[16] = 36
        try Data(data).write(to: url)
        await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
    }
}

extension MediaInventoryTests {
    @Test func delphiMapCoordinates() async throws {
        let map = """
        Start Length Name Class
        0001:00000000 00000010H .text CODE
        Address Publics by Name
        0001:0000000a Unit.Foo
        0001:0000000A Unit.Alias
        Address Publics by Value
        0001:0000000A Unit.Foo
        Line numbers for Unit(Unit.pas) segment .text
        12 0001:0000000a 13 0001:bad! 14 0001:0000000e
        Program entry point at 0001:00000000
        """
        let report = try await inspect("map", Array(map.utf8))
        #expect(report.incomplete)
        #expect(report.groups[2].rows.count == 2)
        #expect(report.groups[2].rows[0].contains("names=1 values=1 firstNameLine=4 firstValueLine=7"))
        #expect(report.groups[3].rows.last?.contains("sourceLine=14") == true)
        #expect(report.groups[4].rows.first?.contains("bytes=16") == true)
        #expect(report.groups[5].rows == ["line=10 address=0001:00000000"])
        let unrelated = Array(#"{"version":3,"sources":[]}"#.utf8)
        await #expect(throws: CocoaError.self) { try await inspect("map", unrelated) }
    }
}

extension MediaInventoryTests {
    @Test func pythonArchiveInventory() async throws {
        let magic: [UInt8] = [77, 69, 73, 12, 11, 10, 11, 14]
        let entry = [24, 0, 3, 3].flatMap { le($0).reversed() } + [0, 115] + Array("main\0\0".utf8)
        let fields = [115, 3, 24, 312].flatMap { le($0).reversed() }
        let cookie = magic + fields + Array(repeating: UInt8(0), count: 64)
        var archive = [UInt8(1), 2, 3] + entry + cookie
        let direct = try await inspect("pkg", archive)
        #expect(direct.groups.last?.rows.first?.contains("type=s") == true)
        #expect(direct.assetRegions.count == 1)
        let embedded = try await inspect("exe", [77, 90] + archive)
        #expect(embedded.groups[0].rows.contains("archiveOffset = 2"))
        // Linux builds keep the archive in the "pydata" section, followed by names and section headers.
        func wide(_ value: Int, _ width: Int) -> [UInt8] { (0..<width).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        let names = Array("\0pydata\0.shstrtab\0".utf8)
        let namesAt = 64 + archive.count, headersAt = namesAt + names.count
        func section(_ name: Int, _ type: Int, _ offset: Int, _ size: Int) -> [UInt8] {
            wide(name, 4) + wide(type, 4) + wide(0, 16) + wide(offset, 8) + wide(size, 8) + wide(0, 24)
        }
        var elf = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] + [UInt8](repeating: 0, count: 9) + wide(2, 2) + wide(62, 2) + wide(1, 4)
        elf += wide(0, 16) + wide(headersAt, 8) + wide(0, 4) + wide(64, 2) + wide(56, 2) + wide(0, 2) + wide(64, 2) + wide(3, 2) + wide(2, 2)
        elf += archive + names + section(0, 0, 0, 0) + section(1, 1, 64, archive.count) + section(8, 3, namesAt, names.count)
        let linux = try await inspect("x86_64", elf)
        #expect(linux.format == "PyInstaller CArchive")
        #expect(linux.groups[0].rows.contains("archiveOffset = 64"))
        archive[10] = 1
        await #expect(throws: CocoaError.self) { try await inspect("pkg", archive) }
    }
}

extension MediaInventoryTests {
    @Test func switchAssetOffsets() async throws {
        var file = [UInt8](repeating: 0, count: 196)
        file[16..<20] = ArraySlice("NRO0".utf8)
        file[24] = 128
        file[36] = 128
        file[128..<132] = ArraySlice("ASET".utf8)
        file[136] = 56
        file[144] = 4
        file[152] = 60
        file[160] = 8
        let image = try await inspect("nro", file)
        #expect(image.groups[1].rows.suffix(2).elementsEqual(["icon.jpg offset=184 bytes=4", "control.nacp offset=188 bytes=8"]))
        file[152] = 58
        await #expect(throws: CocoaError.self) { try await inspect("nro", file) }
        file[159] = 255
        await #expect(throws: CocoaError.self) { try await inspect("nro", file) }
    }

    @Test func switchCompressedText() async throws {
        var file = [UInt8](repeating: 0, count: 256)
        file[0..<4] = ArraySlice("NSO0".utf8)
        file[12] = 9
        file[17] = 1
        file[24] = 8
        file[96] = 9
        file += [128, 0, 0, 0, 0, 16, 0, 0, 0]
        let image = try await inspect("nso", file)
        #expect(image.incomplete)
        #expect(image.groups[0].rows.contains("mod0Offset = 16"))
        #expect(image.groups[0].rows.contains("text.hashMatches = false"))
    }
}

extension MediaInventoryTests {
    @Test func labViewSections() async throws {
        var file = [UInt8](repeating: 0, count: 132)
        file[0..<16] = ArraySlice("RSRC\r\n\0\u{3}LVINLBVW".utf8)
        file[19] = 40
        file[23] = 92
        file[27] = 32
        file[31] = 8
        file[35] = 4
        file[36] = 0x24
        file[37] = 0x10
        file[40..<72] = ArraySlice(file[0..<32])
        file[87] = 52
        file[91] = 88
        file[96..<100] = ArraySlice("vers".utf8)
        file[107] = 16
        file[108..<112] = [255, 255, 255, 255]
        file[128..<132] = [3, 97, 98, 99]
        let report = try await inspect("vi", file)
        #expect(report.groups[0].rows.contains("version = 24.1"))
        #expect(report.groups.last?.rows.first?.contains("index=-1") == true)
        #expect(report.groups.last?.rows.first?.contains("name=\"abc\"") == true)
        file[128] = 4
        await #expect(throws: CocoaError.self) { try await inspect("ctl", file) }
        file[107] = 15
        await #expect(throws: CocoaError.self) { try await inspect("llb", file) }
    }
}

extension MediaInventoryTests {
    @Test func metaTraderRanges() async throws {
        var file = [UInt8](repeating: 0, count: 908)
        file[0..<3] = ArraySlice("EX5".utf8)
        file[3] = 4
        file[20] = 1
        file[24..<28] = ArraySlice(le(748))
        file[28] = 160
        file[752] = 4
        file[756] = 4
        file[776] = 65
        let image = try await inspect("ex5", file)
        #expect(image.assetRegions.count == 2 && !image.incomplete)
        #expect(image.groups.last?.rows.first?.contains("offset=904 bytes=4") == true)
        file[756] = 0
        let unpackedOnly = try await inspect("ex5", file)
        #expect(unpackedOnly.groups.last?.rows.first?.contains("offset=904 bytes=4") == true)
        file[756] = 4
        file[2] = 45
        file[3] = 3
        file[748] = 1
        let broken = try await inspect("ex4", file)
        #expect(broken.groups[0].rows.contains("programType = library"))
        #expect(broken.incomplete && broken.assetRegions.count == 1)
        file[20] = 2
        await #expect(throws: CocoaError.self) { try await inspect("ex4", file) }
    }
}
