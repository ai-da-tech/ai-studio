import Foundation
import Testing
@testable import BuiltinTools

struct SWFInspectionTests {
    private func inspect(_ signature: String, _ body: [UInt8], length: UInt32? = nil) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".swf")
        defer { try? FileManager.default.removeItem(at: url) }
        var file = Data(signature.utf8)
        file.append(13)
        withUnsafeBytes(of: (length ?? UInt32(8 + body.count)).littleEndian) { file.append(contentsOf: $0) }
        file.append(contentsOf: body)
        try file.write(to: url)
        return try await ArtifactInspection.inspect(url)
    }

    private let movie: [UInt8] = [8, 0, 0, 24, 1, 0, 64, 0, 0, 0]
    private let compressed: [UInt8] = [120, 156, 227, 96, 96, 144, 96, 100, 112, 96, 96, 96, 0, 0, 2, 8, 0, 98]

    @Test func equivalentMovies() async throws {
        let raw = try await inspect("FWS", movie)
        let zipped = try await inspect("CWS", compressed, length: 18)
        #expect(!raw.incomplete && !zipped.incomplete)
        #expect(raw.groups.last?.rows == zipped.groups.last?.rows)
        #expect(raw.groups.first?.rows.contains("frameRate = 24.0") == true)
        #expect(raw.groups.last?.rows.first?.contains("ShowFrame code=1 uncompressedOffset=14") == true)
    }

    @Test func longTagAndSignedCoordinates() async throws {
        // Four signed 3-bit values (-2, 3, -1, 2), followed by 7 padding bits.
        let body: [UInt8] = [0x1e, 0x7d, 0, 128, 12, 0, 0, 0xbf, 0x14, 1, 0, 0, 0, 42, 0, 0]
        let report = try await inspect("FWS", body)
        #expect(report.groups.first?.rows.contains("widthTwips = 5") == true)
        #expect(report.groups.first?.rows.contains("heightTwips = 3") == true)
        #expect(report.groups.first?.rows.contains("frameRate = 12.5") == true)
        #expect(report.groups.last?.rows.first?.contains("DoABC code=82") == true)
        #expect(!report.incomplete)
    }

    private func spriteMovie(_ tags: [UInt8], frames: UInt8 = 1) -> [UInt8] {
        let sprite: [UInt8] = [0xc0 + UInt8(4 + tags.count), 9, 7, 0, frames, 0]
        return Array(movie.prefix(6)) + sprite + tags + Array(movie.suffix(4))
    }

    @Test func classAndBlockNamesSurviveReportRoundTrip() async throws {
        let classes: [UInt8] = [9, 19, 1, 0, 0, 0, 77, 97, 105, 110, 0]
        let block: [UInt8] = [0x88, 0x14, 1, 0, 0, 0, 65, 0, 17, 18]
        let body = Array(movie.prefix(6)) + classes + block + Array(movie.suffix(4))
        let report = try await inspect("FWS", body)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(!saved.incomplete)
        #expect(saved.groupID(at: 1) == report.groupID(at: 1))
        let rows = try #require(saved.groups.last?.rows)
        try #require(rows.count == 4)
        #expect(rows[0].contains("id=0 class=\"Main\""))
        #expect(rows[1].contains("flags=1 abcName=\"A\" abcBytes=2"))
    }

    @Test func abcPoolsAndMethods() async throws {
        // One string, an optional parameter with a name, and a second method.
        let pools: [UInt8] = [16, 0, 46, 0, 1, 1, 1, 2, 3, 114, 117, 110, 1, 1, 1]
        let methods: [UInt8] = [2, 1, 0, 0, 1, 136, 1, 0, 12, 1, 0, 0, 1, 0]
        let abc = pools + methods + [0, 0, 0, 0]
        for code in [72, 82] {
            let payload: [UInt8] = code == 72 ? abc : [0, 0, 0, 0, 0] + abc
            var body = Array(movie.prefix(6))
            body += [UInt8(payload.count | ((code & 3) << 6)), UInt8(code >> 2)]
            body += payload
            body += movie.suffix(4)
            let report = try await inspect("FWS", body)
            let row = try #require(report.groups.last?.rows.first)
            #expect(row.contains("abcVersion=46.16 abcStrings=1"))
            #expect(row.contains(#"string[1]="run" abcMethods=2"#))
            #expect(row.hasSuffix(#"method[0]="run" parameters=1 method[1]="run" parameters=0"#))
        }
    }

    private func bodySummary(_ code: [UInt8], trailer: [UInt8] = [0, 0]) -> String {
        let header: [UInt8] = [16, 0, 46, 0, 1, 1, 1, 1, 1, 1, 1]
        let method: [UInt8] = [1, 0, 0, 0, 0]
        // One metadata record, no classes, one script with a method trait.
        let tables: [UInt8] = [1, 0, 0, 0, 1, 0, 1, 1, 1, 0, 0]
        let body: [UInt8] = [1, 0, 2, 1, 0, 1, UInt8(code.count)]
        var data = Data(header + method + tables)
        data.append(contentsOf: body + code + trailer)
        var budget = 1000, textBudget = 4096
        var abc = SWFABC(data, budget: budget)
        return abc.summary(budget: &budget, textBudget: &textBudget)
    }

    @Test func abcInstructions() {
        let summary = bodySummary([0xd0, 0x30, 0x24, 0xff, 0x46, 0x81, 1, 1, 0x48])
        #expect(summary.contains("abcBodies=1 body[0] stack=2 locals=1 codeBytes=9"))
        #expect(summary.hasSuffix("ops=[0:getlocal0, 1:pushscope, 2:pushbyte -1, 4:callproperty 129 1, 8:returnvalue]"))
        #expect(bodySummary([0x09, 0x10, 0xfb, 0xff, 0xff]).hasSuffix("ops=[0:label, 1:jump 0]"))
        #expect(bodySummary([0x11, 0, 0, 0]).hasSuffix("ops=[0:iftrue 4 outOfRange]"))
        #expect(bodySummary([0xff, 0x47]).hasSuffix("ops=[0:unknown(0xFF)]"))
        #expect(bodySummary([0x2c, 0x80]).hasSuffix("ops=[0:invalidOperand]"))
        #expect(bodySummary(Array(repeating: 2, count: 33)).hasSuffix("31:nop, …]"))
    }

    @Test func abcSymbolReferences() {
        var data = Data([16, 0, 46, 0, 1, 1, 1, 5])
        for value in ["pkg", "Child", "Base", "run"] {
            data.append(UInt8(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        // A package namespace, a namespace set, two QNames and one Multiname.
        data.append(contentsOf: [2, 0x16, 1, 2, 1, 1, 4, 7, 1, 2, 7, 1, 3, 9, 4, 1])
        data.append(contentsOf: [1, 0, 0, 0, 0, 0]) // Method and empty metadata.
        data.append(contentsOf: [1, 1, 2, 0, 0, 0, 0, 0, 0, 0]) // Class and empty scripts.
        let code: [UInt8] = [0x58, 0, 0x60, 1, 0x2c, 1, 0x46, 3, 1, 0x44, 1, 0, 0x66, 99, 0x47]
        data.append(contentsOf: [1, 0, 2, 1, 0, 1, UInt8(code.count)])
        data.append(contentsOf: code + [0, 0])
        var budget = 1000, textBudget = 4096
        var abc = SWFABC(data, budget: budget)
        let summary = abc.summary(budget: &budget, textBudget: &textBudget)
        #expect(summary.contains(#"abcClasses=1 class[0]="pkg"::"Child" extends="pkg"::"Base""#))
        #expect(summary.contains(#"0:newclass 0 class="pkg"::"Child", 2:getlex 1 name="pkg"::"Child""#))
        #expect(summary.contains(#"4:pushstring 1 value="pkg", 6:callproperty 3 1 name="run""#))
        #expect(summary.hasSuffix("9:callstatic 1 0, 12:getproperty 99, 14:returnvoid]"))
    }

    @Test func abcSwitchOffsets() {
        // The switch starts at byte 1. Its default jumps forward to byte 12.
        let code: [UInt8] = [9, 0x1b, 11, 0, 0, 1, 255, 255, 255, 11, 0, 0, 0x47]
        #expect(bodySummary(code).hasSuffix("ops=[0:label, 1:lookupswitch default=12 cases=2 [0, 12], 12:returnvoid]"))
        let single: [UInt8] = [0x1b, 0, 0, 0, 0, 255, 255, 255]
        #expect(bodySummary(single).hasSuffix("cases=1 [-1] outOfRange]"))
        let large: [UInt8] = [0x1b, 0, 0, 0, 16] + Array(repeating: 0, count: 48) + [57, 0, 0, 0x47]
        #expect(bodySummary(large).hasSuffix("…] outOfRange, 56:returnvoid]"))
        for bad: [UInt8] in [[0x1b, 0, 0], [0x1b, 0, 0, 0, 0, 1, 2], [0x1b, 0, 0, 0, 255, 255, 255, 255, 3]] {
            #expect(bodySummary(bad).hasSuffix("ops=[0:invalidOperand]"))
        }
    }

    @Test func abcMixedOperands() {
        let code: [UInt8] = [0xef, 1, 129, 1, 255, 0, 0x32, 1, 2, 0xc2, 3, 0xc5, 0xac, 0x48]
        #expect(bodySummary(code).hasSuffix("ops=[0:debug 1 129 255 0, 6:hasnext2 1 2, 9:inclocal_i 3, 11:add_i, 12:strictequals, 13:returnvalue]"))
        #expect(bodySummary([0xef, 1, 2, 3]).hasSuffix("ops=[0:invalidOperand]"))
    }

    @Test func abcBodyBoundaries() {
        let valid = bodySummary([0x47], trailer: [1, 0, 1, 0, 0, 0, 0])
        #expect(valid.hasSuffix("ops=[0:returnvoid]"))
        for trailer: [UInt8] in [[], [0], [0, 0, 1], [1, 0, 1, 1, 0, 0, 0], [0, 1, 1, 7]] {
            #expect(bodySummary([0x47], trailer: trailer).hasSuffix("abcTables=invalid"))
        }
    }

    @Test func abcBounds() async throws {
        let header: [UInt8] = [16, 0, 46, 0]
        for tail: [UInt8] in [[128, 128, 128, 128, 4], [1, 1, 1, 2, 8, 65], [1, 1, 1, 1, 1, 1, 2, 255]] {
            let abc = header + tail
            let tag = [UInt8(abc.count), 18] + abc
            let report = try await inspect("FWS", Array(movie.prefix(6)) + tag + Array(movie.suffix(4)))
            #expect(report.groups.last?.rows.first?.hasSuffix("abcTables=invalid") == true)
            #expect(report.groups.first?.rows.contains("observedFrames = 1") == true)
        }
        var budget = 1, textBudget = 32
        var limited = SWFABC(Data(header + [1, 1]), budget: budget)
        let summary = limited.summary(budget: &budget, textBudget: &textBudget)
        #expect(summary.hasSuffix("abcTables=limit"))
        #expect(budget == 0)
    }

    @Test func labelsAndAssetReferences() async throws {
        let color: [UInt8] = [0x43, 2, 0, 128, 255]
        let label: [UInt8] = [0xc3, 10, 65, 0, 1]
        let exports: [UInt8] = [6, 14, 1, 0, 7, 0, 66, 0]
        let imports: [UInt8] = [0xca, 17, 88, 0, 1, 0, 1, 0, 8, 0, 67, 0]
        let tags = color + label + exports + imports
        let report = try await inspect("FWS", Array(movie.prefix(6)) + tags + Array(movie.suffix(4)))
        #expect(!report.incomplete)
        let rows = try #require(report.groups.last?.rows)
        try #require(rows.count == 6)
        #expect(rows[0].hasSuffix("rgb=#0080FF"))
        #expect(rows[1].hasSuffix(#"frame=1 label="A" namedAnchor=true"#))
        #expect(rows[2].hasSuffix(#"id=7 asset="B""#))
        #expect(rows[3].hasSuffix(#"source="X" symbols=1 id=8 asset="C""#))
        for bad: [UInt8] in [[0xc1, 10, 65], [0xc2, 17, 88, 0], [2, 14, 1, 0]] {
            let broken = try await inspect("FWS", Array(movie.prefix(6)) + bad + Array(movie.suffix(4)))
            #expect(broken.incomplete)
            #expect(broken.groups.first?.rows.contains("endTag = true") == true)
        }
    }

    @Test func boundedNamesAndTags() async throws {
        for tag: [UInt8] in [[5, 19, 1, 0, 7, 0, 65], [0x85, 0x14, 0, 0, 0, 0, 65]] {
            let body = Array(movie.prefix(6)) + tag + Array(movie.suffix(4))
            let report = try await inspect("FWS", body)
            #expect(report.incomplete)
            #expect(report.groups.first?.rows.contains("endTag = true") == true)
        }
        let showFrame: [UInt8] = [64, 0]
        let tags = Array(repeating: showFrame, count: 5001).flatMap { $0 }
        let limited = try await inspect("FWS", Array(movie.prefix(6)) + tags + [0, 0])
        #expect(limited.incomplete)
        #expect(limited.groups.last?.rows.count == 5000)
    }

    @Test func attributesAndBinaryPayload() async throws {
        let flags: [UInt8] = [0x44, 0x11, 25, 0, 0, 0]
        let binary: [UInt8] = [0xc9, 0x15, 5, 0, 0, 0, 0, 0, 97, 98, 99]
        let body = Array(movie.prefix(6)) + flags + binary + Array(movie.suffix(4))
        let report = try await inspect("FWS", body)
        let rows = try #require(report.groups.last?.rows)
        try #require(rows.count == 4)
        #expect(rows[0].contains("actionScript3=true useNetwork=true hasMetadata=true"))
        #expect(rows[1].contains("characterID=5 payloadBytes=3"))
        #expect(rows[1].hasSuffix("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    }

    @Test(.enabled(if: SWFInspection.xzExecutable != nil))
    func lzmaMovie() async throws {
        let bytes: [UInt8] = [19, 0, 0, 0, 93, 0, 0, 128, 0,
                              0, 4, 0, 48, 203, 24, 7, 26, 101, 103, 165, 93, 159, 255, 255, 237, 114, 0, 0]
        let raw = try await inspect("FWS", movie)
        let report = try await inspect("ZWS", bytes, length: 18)
        #expect(!report.incomplete)
        #expect(report.groups.last?.rows == raw.groups.last?.rows)
        for size: UInt32 in [17, 19, .max] {
            let bad = try await inspect("ZWS", bytes, length: size)
            #expect(bad.incomplete)
        }
        let corrupt = try await inspect("ZWS", bytes.dropLast() + [1], length: 18)
        #expect(corrupt.incomplete)
    }

    @Test func lzmaHeaderDiagnostics() async throws {
        let header: [UInt8] = [2, 0, 0, 0, 93, 0, 0, 128, 0]
        let report = try await inspect("ZWS", header + [0, 1], length: 18)
        #expect(report.incomplete)
        #expect(report.groups.first?.rows.contains("dictionaryBytes = 8388608") == true)
        #expect(report.groups.first?.rows.contains("compressedLengthMismatch") == false)
        let truncated = try await inspect("ZWS", header, length: 18)
        #expect(truncated.groups.first?.rows.contains("compressedLengthMismatch") == true)
    }

    @Test func spriteTimeline() async throws {
        let report = try await inspect("FWS", spriteMovie([64, 0, 0, 0]))
        #expect(!report.incomplete)
        #expect(report.groups.first?.rows.contains("observedFrames = 1") == true)
        let rows = try #require(report.groups.last?.rows)
        try #require(rows.count == 5)
        #expect(rows[0].contains("spriteID=7 declaredFrames=1 observedFrames=1 endTag=true"))
        #expect(rows[1].contains("uncompressedOffset=20 bytes=0 parentSprite=7"))
        #expect(rows[3].contains("uncompressedOffset=24 bytes=0"))
        #expect(!rows[3].contains("parentSprite"))
    }

    @Test func spriteBoundaries() async throws {
        for tags: [UInt8] in [[64, 0], [0, 0], [64, 0, 0, 0, 0, 0], [192, 9, 64, 0, 0, 0]] {
            let report = try await inspect("FWS", spriteMovie(tags))
            #expect(report.incomplete)
            #expect(report.groups.first?.rows.contains("endTag = true") == true)
        }
        for tags: [UInt8] in [[64], [255, 2, 1, 0], [129, 0]] {
            await #expect(throws: CocoaError.self) { try await inspect("FWS", spriteMovie(tags)) }
        }
    }

    @Test func malformedAndPartialMovies() async throws {
        for bytes in [movie + [0], Array(movie.dropLast(2)), Array(movie.prefix(6)) + [0, 0]] {
            let report = try await inspect("FWS", bytes)
            #expect(report.incomplete)
        }
        let unsupported = try await inspect("ZWS", movie)
        #expect(unsupported.incomplete)
        await #expect(throws: CocoaError.self) { try await inspect("FWS", movie, length: 17) }
        await #expect(throws: CocoaError.self) { try await inspect("CWS", compressed + [0], length: 18) }
        await #expect(throws: CocoaError.self) { try await inspect("CWS", compressed, length: .max) }
        await #expect(throws: CocoaError.self) { try await inspect("FWS", Array(movie.prefix(6)) + [63, 1, 255, 255, 255, 255]) }
    }
}
