import Foundation
import Testing
@testable import BuiltinTools

struct UEFIFirmwareTests {
    private static let ovmf = "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"

    private func inspect(_ name: String, _ data: Data) async throws -> ArtifactInspection {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: name)
        try data.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.groups.map(\.rows) == report.groups.map(\.rows))
        #expect(remote.incomplete == report.incomplete)
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    private func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }

    private func guid(_ text: String) -> [UInt8] {
        let hex = text.replacingOccurrences(of: "-", with: "")
        let b = stride(from: 0, to: 32, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
        return [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...]
    }

    private func utf16z(_ text: String) -> [UInt8] { text.utf16.flatMap { le(UInt64($0), 2) } + [0, 0] }

    /// A firmware volume header with a valid checksum followed by `body`, padded to `size` with 0xFF.
    private func volume(_ kind: String, _ body: [UInt8], size: Int) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 16) + guid(kind) + le(UInt64(size), 8) + Array("_FVH".utf8)
        header += le(0x0004_feff, 4) + le(72, 2) + le(0, 2) + le(0, 2) + [0, 2]
        header += le(UInt64(size / 0x1000), 4) + le(0x1000, 4) + le(0, 8)
        let sum = stride(from: 0, to: 72, by: 2).reduce(UInt16(0)) { $0 &+ (UInt16(header[$1]) | UInt16(header[$1 + 1]) << 8) }
        header.replaceSubrange(50..<52, with: le(UInt64(0 &- sum), 2))
        return header + body + [UInt8](repeating: 0xff, count: size - 72 - body.count)
    }

    private func section(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        let raw = le(UInt64(4 + body.count), 3) + [type] + body
        return raw + [UInt8](repeating: 0, count: (4 - raw.count % 4) % 4)
    }

    private func ffs(_ name: String, _ type: UInt8, _ body: [UInt8], declaredSize: Int? = nil) -> [UInt8] {
        let raw = guid(name) + [0, 0, type, 0] + le(UInt64(declaredSize ?? 24 + body.count), 3) + [0xf8] + body
        return raw + [UInt8](repeating: 0xff, count: (8 - raw.count % 8) % 8)
    }

    private func image(truncated: Bool = false) -> Data {
        // Flash descriptor: regions at 0x40 — descriptor 0x0000-0x1000 and BIOS 0x1000-0x5000.
        var flash = [UInt8](repeating: 0xff, count: 0x1000)
        flash.replaceSubrange(0x10..<0x14, with: le(0x0ff0_a55a, 4))
        flash.replaceSubrange(0x14..<0x18, with: le(0x04 << 16, 4))
        flash.replaceSubrange(0x40..<0x48, with: le(0x0000_0000, 4) + le(0x0004_0001, 4))
        flash.replaceSubrange(0x48..<0x4c, with: le(0x0000_7fff, 4))

        let pe = section(0x10, Array("MZ".utf8) + [UInt8](repeating: 0x90, count: 62))
        let driver = ffs("11111111-2222-3333-4444-555555555555", 0x07, section(0x15, utf16z("DemoDxe")) + pe)
        let nvarBody = Array("NVAR".utf8) + le(10 + 1 + 5 + 3, 2) + le(0xffffff, 3) + [0x83, 0] + Array("Boot\0".utf8) + [1, 2, 3]
            + Array("NVAR".utf8) + le(10 + 4, 2) + le(0xffffff, 3) + [0x88] + [9, 9, 9, 9]
        let nvar = ffs("CEF5B9A3-476D-497F-9FDC-E98143E0422C", 0x01, nvarBody)
        let broken = ffs("99999999-9999-9999-9999-999999999999", 0x07, [], declaredSize: 0x2000)
        let code = volume("8C8CE578-8A3D-4F1C-9935-896185C32DD3", driver + nvar + (truncated ? broken : []), size: 0x2000)

        let name = utf16z("SecureBoot")
        let variable = le(0x55aa, 2) + [0x3f, 0] + le(7, 4) + le(0, 8) + [UInt8](repeating: 0, count: 16) + le(0, 4)
            + le(UInt64(name.count), 4) + le(1, 4) + guid("8BE4DF61-93CA-11D2-AA0D-00E098032B8C") + name + [1]
        let store = guid("AAF32C78-947B-439A-A180-2E144EC37792") + le(0x1000 - 72, 4) + [0x5a, 0xfe] + [UInt8](repeating: 0, count: 6) + variable
        let vars = volume("FFF12B8D-7696-4C8B-A985-2747075B4F50", store, size: 0x2000)
        return Data(flash + code + vars)
    }

    @Test func synthesizedFlashImage() async throws {
        let report = try await inspect("demo.rom", image())
        #expect(!report.incomplete)
        #expect(rows(report, "firmware") == ["size = 20480", "volumes = 2", "files = 2", "executableSections = 1",
                                             "variables = 3", "variableValues = notShown"])
        #expect(rows(report, "flashRegions") == ["Descriptor 0x0-0x1000 size=4096", "BIOS 0x1000-0x5000 size=16384"])
        #expect(rows(report, "volumes") == ["0x1000 size=8192 FFS2", "0x3000 size=8192 NVRAM variableStore=authenticated"])
        #expect(rows(report, "files").first == "11111111-2222-3333-4444-555555555555 DRIVER size=112 offset=0x1048 name=\"DemoDxe\" sections=UI,PE32")
        #expect(rows(report, "handoffs") == ["PE32 offset=0x1078 length=64"])
        #expect(rows(report, "variables") == ["nvar \"Boot\" guidIndex=0 dataBytes=3 valid,runtime",
                                              "nvar update dataBytes=4 valid",
                                              "\"SecureBoot\" vendor=8BE4DF61-93CA-11D2-AA0D-00E098032B8C attributes=NV+BS+RT dataBytes=1 added"])

        let cut = try await inspect("cut.fd", image(truncated: true))
        #expect(cut.incomplete)
        #expect(rows(cut, "files").last?.hasSuffix("unreadable size=8192") == true)

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let foreign = folder.appending(path: "plain.rom")
        try Data(repeating: 0x42, count: 4096).write(to: foreign)
        await #expect(throws: (any Error).self) { try await ArtifactInspection.inspect(foreign) }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: ovmf)))
    func qemuOVMFImage() async throws {
        let report = try await inspect("edk2-aarch64-code.fd", Data(contentsOf: URL(fileURLWithPath: Self.ovmf)))
        #expect(!report.incomplete)
        #expect(rows(report, "volumes").first?.hasSuffix(" FFS2") == true)
        let files = rows(report, "files")
        #expect(files.contains { $0.contains(" PEI_CORE ") && $0.contains("name=\"PeiCore\"") })
        #expect(files.contains { $0.contains(" FV_IMAGE ") && $0.contains("GUID_DEFINED(LZMA)") })
        // FVMAIN_COMPACT holds one LZMA section; its DXE volume is decompressed and walked.
        #expect(rows(report, "firmware").contains { $0.hasPrefix("decompressedSections = 1 LZMA bytes=") })
        #expect(!rows(report, "firmware").contains { $0.hasPrefix("compressedSections") })
        #expect(files.contains { $0.contains(" DXE_CORE ") && $0.contains("name=\"DxeCore\"") && $0.hasSuffix(" inLZMA@0x4ee10") })
        #expect(files.filter { $0.contains(" DRIVER ") && $0.contains("inLZMA@") }.count > 50)
        #expect(rows(report, "handoffs").contains { $0.hasPrefix("PE32 offset=") && $0.hasSuffix(" inLZMA@0x4ee10") })
    }

    /// An EDK2-style LZMA GUID-defined section: python's lzma "alone" output with the real size patched in.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func lzmaSection() async throws {
        let pe = section(0x10, Array("MZ".utf8) + [UInt8](repeating: 0x90, count: 62))
        let inner = section(0x15, utf16z("Packed")) + pe
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(inner).write(to: folder.appending(path: "in"))
        let run = try await ProcessRunner.run("/usr/bin/python3", ["-I", "-c",
            "import lzma,sys;d=open(sys.argv[1],'rb').read();c=bytearray(lzma.compress(d,format=lzma.FORMAT_ALONE));"
            + "c[5:13]=len(d).to_bytes(8,'little');open(sys.argv[2],'wb').write(c)",
            folder.appending(path: "in").path, folder.appending(path: "out").path], in: folder, timeout: .seconds(60))
        try #require(run.status == 0, "\(run.output)")
        let packed = [UInt8](try Data(contentsOf: folder.appending(path: "out")))
        #expect(LZMADecoder.decode(Data(packed), limit: 1 << 20).map([UInt8].init) == inner)
        #expect(LZMADecoder.decode(Data(packed), limit: inner.count - 1) == nil)

        func flash(_ payload: [UInt8]) -> Data {
            let body = guid("EE4E5898-3914-4259-9D6E-DC7BD79403CF") + le(24, 2) + le(1, 2) + payload
            let file = ffs("11111111-2222-3333-4444-555555555555", 0x07, section(0x02, body))
            return Data(volume("8C8CE578-8A3D-4F1C-9935-896185C32DD3", file, size: 0x1000))
        }
        let report = try await inspect("packed.fd", flash(packed))
        #expect(!report.incomplete)
        #expect(rows(report, "firmware").contains("decompressedSections = 1 LZMA bytes=\(inner.count)"))
        #expect(rows(report, "files").first?.hasSuffix("name=\"Packed\" sections=UI,PE32,GUID_DEFINED(LZMA)") == true)
        #expect(rows(report, "handoffs") == ["PE32 offset=0x18 length=64 inLZMA@0x60"])

        var corrupt = packed
        corrupt.removeLast(corrupt.count / 2)
        let broken = try await inspect("broken.fd", flash(corrupt))
        #expect(broken.incomplete)
        #expect(rows(broken, "firmware").contains("compressedSections = 1 notDecompressed"))
    }

    /// LZMAF86: python3 applies the x86 BCJ filter (raw LZMA1 + X86, decoded back without X86) before the LZMA wrap.
    @Test
    func lzmaF86Section() async throws {
        // Calls and jumps (E8/E9 with 00/FF high bytes) are what BCJ rewrites; the PE body is full of them.
        var code: [UInt8] = Array("MZ".utf8)
        for i in 0..<200 { code += [0xE8, UInt8(i), 0x10, 0x00, 0x00, 0x90, 0xE9, UInt8(255 - i), 0xFF, 0xFF, 0xFF, 0x55] }
        let inner = section(0x15, utf16z("Filtered")) + section(0x10, code)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(inner).write(to: folder.appending(path: "in"))
        let run = try await ProcessRunner.run("/usr/bin/python3", ["-I", "-c",
            "import lzma,sys;d=open(sys.argv[1],'rb').read();L={'id':lzma.FILTER_LZMA1};"
            + "x=lzma.decompress(lzma.compress(d,format=lzma.FORMAT_RAW,filters=[{'id':lzma.FILTER_X86},L]),format=lzma.FORMAT_RAW,filters=[L]);"
            + "assert x!=d;open(sys.argv[3],'wb').write(x);"
            + "c=bytearray(lzma.compress(x,format=lzma.FORMAT_ALONE));c[5:13]=len(x).to_bytes(8,'little');open(sys.argv[2],'wb').write(c)",
            folder.appending(path: "in").path, folder.appending(path: "out").path, folder.appending(path: "bcj").path],
            in: folder, timeout: .seconds(60))
        try #require(run.status == 0, "\(run.output)")
        let filtered = try Data(contentsOf: folder.appending(path: "bcj"))
        #expect([UInt8](LZMADecoder.x86Decode(filtered)) == inner)
        let packed = [UInt8](try Data(contentsOf: folder.appending(path: "out")))
        let body = guid("D42AE6BD-1352-4BFB-909A-CA72A6EAE889") + le(24, 2) + le(1, 2) + packed
        let file = ffs("11111111-2222-3333-4444-555555555555", 0x07, section(0x02, body))
        let report = try await inspect("f86.fd", Data(volume("8C8CE578-8A3D-4F1C-9935-896185C32DD3", file, size: 0x2000)))
        #expect(!report.incomplete)
        #expect(rows(report, "files").first?.hasSuffix("name=\"Filtered\" sections=UI,PE32,GUID_DEFINED(LZMAF86)") == true)
        #expect(rows(report, "handoffs").first?.hasPrefix("PE32 ") == true)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/brotli")))
    func brotliSection() async throws {
        var code: [UInt8] = Array("MZ".utf8)
        for i in 0..<300 { code += [UInt8(i & 0xff), 0x90, 0x55, 0xC3] }
        let inner = section(0x15, utf16z("Squeezed")) + section(0x10, code)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(inner).write(to: folder.appending(path: "in"))
        let run = try await ProcessRunner.run("/opt/homebrew/bin/brotli", ["-c", "in"], in: folder, timeout: .seconds(60), retainData: true)
        let stream = [UInt8](try #require(run.completeData))
        try #require(run.status == 0 && !stream.isEmpty)
        // EDK2 header: decoded size, then scratch size, 8 bytes each.
        let packed = le(UInt64(inner.count), 8) + le(0x1000, 8) + stream
        func firmware(_ payload: [UInt8]) async throws -> ArtifactInspection {
            let body = guid("3D532050-5CDA-4FD0-879E-0F7F630D5AFB") + le(24, 2) + le(1, 2) + payload
            let file = ffs("11111111-2222-3333-4444-555555555555", 0x07, section(0x02, body))
            return try await inspect("brotli.fd", Data(volume("8C8CE578-8A3D-4F1C-9935-896185C32DD3", file, size: 0x2000)))
        }
        let report = try await firmware(packed)
        #expect(!report.incomplete)
        #expect(rows(report, "files").first?.hasSuffix("name=\"Squeezed\" sections=UI,PE32,GUID_DEFINED(Brotli)") == true)
        #expect(rows(report, "handoffs").first?.contains("inBrotli@") == true)
        let cut = try await firmware(Array(packed.prefix(packed.count - 8)))
        #expect(cut.incomplete)
    }

    /// Reference streams come from EDK2's EfiCompress/TianoCompress in the uefi_firmware Python package (set REA_TIANO_PYTHON).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REA_TIANO_PYTHON"] != nil))
    func tianoAndEFISections() async throws {
        let python = ProcessInfo.processInfo.environment["REA_TIANO_PYTHON"]!
        var code: [UInt8] = Array("MZ".utf8)
        for i in 0..<3000 { code += [UInt8(i & 0xff), 0x90, UInt8((i * 7) & 0xff), 0xC3] }
        // Skewed pseudo-random bytes give long codes (past the lookup tables) and several blocks.
        var seed: UInt32 = 1
        for _ in 0..<150_000 { seed = seed &* 1_103_515_245 &+ 12345; let r = UInt8(seed >> 24); code.append(r < 200 ? r & 0x0f : r) }
        let inner = section(0x15, utf16z("Tightly")) + section(0x10, code)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(inner).write(to: folder.appending(path: "in"))
        let run = try await ProcessRunner.run(python, ["-I", "-c",
            "import sys,uefi_firmware.efi_compressor as e;d=open(sys.argv[1],'rb').read();"
            + "open(sys.argv[2],'wb').write(e.EfiCompress(d,len(d)));open(sys.argv[3],'wb').write(e.TianoCompress(d,len(d)))",
            folder.appending(path: "in").path, folder.appending(path: "efi").path, folder.appending(path: "tiano").path],
            in: folder, timeout: .seconds(60))
        try #require(run.status == 0, "\(run.output)")
        let efi = try Data(contentsOf: folder.appending(path: "efi")), tiano = try Data(contentsOf: folder.appending(path: "tiano"))
        #expect(TianoDecoder.decode(efi, tiano: false, limit: 1 << 20).map([UInt8].init) == inner)
        #expect(TianoDecoder.decode(tiano, tiano: true, limit: 1 << 20).map([UInt8].init) == inner)
        #expect(TianoDecoder.decode(tiano.prefix(tiano.count / 2), tiano: true, limit: 1 << 20) == nil)

        func firmware(_ sectionBytes: [UInt8]) async throws -> ArtifactInspection {
            let file = ffs("11111111-2222-3333-4444-555555555555", 0x07, sectionBytes)
            return try await inspect("tiano.fd", Data(volume("8C8CE578-8A3D-4F1C-9935-896185C32DD3", file, size: 0x40000)))
        }
        let standard = try await firmware(section(0x01, le(UInt64(inner.count), 4) + [1] + [UInt8](efi)))
        #expect(!standard.incomplete)
        #expect(rows(standard, "files").first?.hasSuffix("name=\"Tightly\" sections=UI,PE32,COMPRESSION(EFI)") == true)
        #expect(rows(standard, "handoffs").first?.contains("inTiano@") == true)
        let guided = try await firmware(section(0x02, guid("A31280AD-481E-41B6-95E8-127F4C984779") + le(24, 2) + le(1, 2) + [UInt8](tiano)))
        #expect(!guided.incomplete)
        #expect(rows(guided, "files").first?.hasSuffix("sections=UI,PE32,GUID_DEFINED(Tiano)") == true)
        let cut = try await firmware(section(0x02, guid("A31280AD-481E-41B6-95E8-127F4C984779") + le(24, 2) + le(1, 2) + [UInt8](tiano.prefix(40))))
        #expect(cut.incomplete)
    }
}
