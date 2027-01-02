import CryptoKit
import Foundation

/// Only a local inspection can issue a region. Saved report rows never grant file access.
public struct GPUAssetRegion: Sendable {
    public let label: String
    public let suggestedFilename: String?
    fileprivate let source: URL
    fileprivate let offset: UInt64
    fileprivate let count: Int
    fileprivate let digest: SHA256.Digest
    private let qtDecoder: QtResourceInspection.Decoder?

    init(label: String, source: URL, offset: UInt64, count: Int, digest: SHA256.Digest,
         suggestedFilename: String? = nil, qtDecoder: QtResourceInspection.Decoder? = nil) {
        self.qtDecoder = qtDecoder
        self.suggestedFilename = suggestedFilename
        self.label = label
        self.source = source
        self.offset = offset
        self.count = count
        self.digest = digest
    }

    public func contents() async throws -> Data {
        try Task.checkCancellation()
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        try file.seek(toOffset: offset)
        var data = Data()
        while data.count < count {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: min(count - data.count, 256 * 1024)), !part.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data.append(part)
        }
        guard SHA256.hash(data: data) == digest else { throw CocoaError(.fileReadCorruptFile) }
        if let qtDecoder { return try await qtDecoder.decode(data) }
        return data
    }

    public func export(to destination: URL) async throws {
        guard destination.isFileURL,
              destination.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL
        else { throw CocoaError(.fileWriteNoPermission) }
        if FileManager.default.fileExists(atPath: destination.path) {
            let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
            guard let original = try source.resourceValues(forKeys: keys).fileResourceIdentifier,
                  let target = try destination.resourceValues(forKeys: keys).fileResourceIdentifier,
                  !original.isEqual(target) else { throw CocoaError(.fileWriteNoPermission) }
        }
        let data = try await contents()
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }
}

/// Static inventory with bounded region hashing. File offsets are checked before seeking, including 64-bit KTX2 ranges.
enum GPUAssetInspection {
    static let extensions = ["dds", "glb", "ktx", "ktx2"]

    static func inspect(_ file: FileHandle, source: URL) throws -> ArtifactInspection {
        let size = try file.seekToEnd()
        let invalid = CocoaError(.fileReadCorruptFile)
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard offset <= size, UInt64(count) <= size - offset else { throw invalid }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
            return data
        }
        let header = try read(0, Int(min(size, 148)))
        var bigEndian = false
        func number(_ bytes: Data, _ start: Int, _ length: Int = 4) throws -> UInt64 {
            guard start + length <= bytes.count else { throw invalid }
            var value: UInt64 = 0
            for index in 0..<length {
                let position = bigEndian ? index : length - 1 - index
                value = (value << 8) | UInt64(bytes[start + position])
            }
            return value
        }
        func word(_ start: Int) throws -> UInt64 { try number(header, start) }
        var facts = ["bytes = \(size)"], regions = [String]()
        var ranges = [Range<UInt64>]()
        func region(_ name: String, _ offset: UInt64, _ length: UInt64) throws {
            guard offset <= size, length <= size - offset, regions.count < 5000 else { throw invalid }
            ranges.append(offset..<(offset + length))
            regions.append("\(name) offset=\(offset) bytes=\(length)")
        }
        func fields(_ names: [String], at start: Int) throws {
            for (index, name) in names.enumerated() {
                facts.append(name + " = " + String(try word(start + index * 4)))
            }
        }
        // A lower bound allows row padding and extra data without rejecting a readable inventory.
        var warnings = [String]()
        func checkSize(_ label: String, bytes: UInt64, width: UInt64, height: UInt64, depth: UInt64,
                       images: UInt64, levels: Range<UInt64>, block: UInt64, blockBytes: UInt64) {
            var minimum: UInt64 = 0
            for level in levels {
                let columns = (max(1, width >> level) + block - 1) / block
                let rows = (max(1, height >> level) + block - 1) / block
                var levelBytes = blockBytes
                for factor in [columns, rows, max(1, depth >> level), images] {
                    let product = levelBytes.multipliedReportingOverflow(by: factor)
                    guard !product.overflow else {
                        warnings.append("\(label) sizeOverflow")
                        return
                    }
                    levelBytes = product.partialValue
                }
                guard levelBytes <= UInt64.max - minimum else {
                    warnings.append("\(label) sizeOverflow")
                    return
                }
                minimum += levelBytes
            }
            if bytes < minimum { warnings.append("\(label) bytes=\(bytes) minimumBytes=\(minimum)") }
        }
        let format: String
        var partial = false
        if header.starts(with: "DDS ".utf8) {
            format = "DDS"
            guard try word(4) == 124, try word(76) == 32, try word(12) > 0, try word(16) > 0 else { throw invalid }
            try fields(["flags", "height", "width", "pitchOrLinearSize", "depth", "mipCount"], at: 8)
            try fields(["pixelFlags", "fourCC", "rgbBits"], at: 80)
            try fields(["caps", "caps2", "caps3", "caps4"], at: 108)
            let code = header[84..<88]
            if code.allSatisfy({ (32...126).contains($0) }) {
                facts.append("fourCCText = " + String(decoding: code, as: UTF8.self))
            }
            let dx10 = code.elementsEqual("DX10".utf8)
            if dx10 {
                try fields(["dxgiFormat", "dimension", "misc", "arraySize", "misc2"], at: 128)
                guard try word(140) > 0 else { throw invalid }
            }
            let start: UInt64 = dx10 ? 148 : 128
            guard size > start else { throw invalid }
            try region("payload", start, size - start)
            let layout: (UInt64, UInt64)?
            if dx10 {
                switch try word(128) {
                case 27...32: layout = (1, 4)
                case 70...72: layout = (4, 8)
                case 73...78: layout = (4, 16)
                default: layout = nil
                }
            } else {
                switch String(decoding: code, as: UTF8.self) {
                case "DXT1": layout = (4, 8)
                case "DXT2", "DXT3", "DXT4", "DXT5": layout = (4, 16)
                default: layout = nil
                }
            }
            if let (block, stride) = layout {
                let layers = dx10 ? try word(140) : 1
                let faces: UInt64 = try dx10 && (word(136) & 4 != 0) ? 6 : 1
                let depth = try word(8) & 0x800000 != 0 ? word(24) : 1
                let levels = try word(8) & 0x20000 != 0 ? max(1, word(28)) : 1
                let largest = try max(word(16), word(12), depth)
                let limit = UInt64(UInt64.bitWidth - largest.leadingZeroBitCount)
                if levels > limit { warnings.append("mipCount=\(levels) maximum=\(limit)") }
                try checkSize("payload", bytes: size - start, width: word(16), height: word(12), depth: depth,
                              images: layers * faces, levels: 0..<min(levels, limit), block: block, blockBytes: stride)
            }
        } else if header.starts(with: "glTF".utf8) {
            format = "GLB"
            guard try word(4) == 2 else { throw invalid }
            let end = try word(8)
            guard end <= size, end >= 20 else { throw invalid }
            try fields(["version", "declaredBytes"], at: 4)
            var cursor: UInt64 = 12
            while cursor < end {
                try Task.checkCancellation()
                guard end - cursor >= 8 else { throw invalid }
                let chunk = try read(cursor, 8)
                let length = try number(chunk, 0)
                let kind = try number(chunk, 4)
                guard length % 4 == 0, length <= end - cursor - 8,
                      cursor != 12 || (kind == 0x4e4f534a && length > 0) else { throw invalid }
                let name = kind == 0x4e4f534a ? "JSON" : (kind == 0x004e4942 ? "BIN" : String(kind, radix: 16))
                try region(name, cursor + 8, length)
                cursor += length + 8
            }
            partial = end != size
        } else {
            let signature = Array(header.prefix(12))
            let first = [UInt8(0xab)] + Array("KTX 11".utf8) + [0xbb, 13, 10, 26, 10]
            let second = [UInt8(0xab)] + Array("KTX 20".utf8) + [0xbb, 13, 10, 26, 10]
            guard signature == first || signature == second else { throw invalid }
            if signature == first {
                format = "KTX"
                let marker = try word(12)
                guard marker == 0x04030201 || marker == 0x01020304 else { throw invalid }
                bigEndian = marker == 0x01020304
                try fields(["glType", "typeSize", "glFormat", "internalFormat", "baseFormat", "width",
                            "height", "depth", "arrayElements", "faces", "mipCount", "metadataBytes"], at: 16)
                let levels = max(1, try word(56)), faces = try word(52)
                guard levels <= 32, faces == 1 || faces == 6, try word(36) > 0 else { throw invalid }
                let metadata = try word(60)
                try region("metadata", 64, metadata)
                var cursor = 64 + metadata
                let separateFaces = try word(48) == 0 ? faces : 1
                let rgba8 = try word(16) == 5121 && word(24) == 6408
                for level in 0..<levels {
                    let bytes = try number(read(cursor, 4), 0)
                    guard bytes > 0 else { throw invalid }
                    if rgba8 {
                        let images = try max(1, word(48)) * faces / separateFaces
                        try checkSize("level=\(level)", bytes: bytes, width: word(36), height: word(40),
                                      depth: word(44), images: images, levels: level..<(level + 1), block: 1, blockBytes: 4)
                    }
                    cursor += 4
                    for face in 0..<separateFaces {
                        try region("level=\(level) face=\(face)", cursor, bytes)
                        cursor += (bytes + 3) & ~UInt64(3)
                    }
                }
                guard cursor <= size else { throw invalid }
                partial = cursor != size
            } else {
                format = "KTX2"
                try fields(["vkFormat", "typeSize", "width", "height", "depth", "layers", "faces",
                            "levelCount", "supercompression"], at: 12)
                let levels = max(1, try word(40)), faces = try word(36)
                guard levels <= 32, faces == 1 || faces == 6, try word(20) > 0 else { throw invalid }
                try region("headerAndIndex", 0, 80 + levels * 24)
                try region("descriptor", word(48), word(52))
                try region("metadata", word(56), word(60))
                try region("supercompressionData", number(header, 64, 8), number(header, 72, 8))
                let vkFormat = try word(12)
                let compression = try word(44)
                for level in 0..<levels {
                    let row = try read(80 + level * 24, 24)
                    let length = try number(row, 8, 8)
                    guard length > 0 else { throw invalid }
                    let unpacked = try number(row, 16, 8)
                    if compression == 0, length != unpacked {
                        warnings.append("level=\(level) storedBytes=\(length) unpackedBytes=\(unpacked)")
                    }
                    if compression == 0 || compression == 2 || compression == 3 {
                        let bytes = compression == 0 ? length : unpacked
                        if (37...43).contains(vkFormat) || (131...138).contains(vkFormat) {
                            try checkSize("level=\(level)", bytes: bytes, width: word(20), height: word(24),
                                          depth: word(28), images: max(1, word(32)) * faces, levels: level..<(level + 1),
                                          block: vkFormat < 131 ? 1 : 4,
                                          blockBytes: vkFormat < 131 ? 4 : (vkFormat <= 134 ? 8 : 16))
                        }
                    }
                    try region("level=\(level) unpackedBytes=\(unpacked)", number(row, 0, 8), length)
                }
                let ordered = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
                for (left, right) in zip(ordered, ordered.dropFirst()) where left.overlaps(right) { throw invalid }
            }
        }
        return try regionReport(format: format, source: source, facts: facts, regions: regions, ranges: ranges,
                                incomplete: partial, warnings: warnings, read: read)
    }

    static func regionReport(format: String, source: URL, facts: [String], regions: [String],
                             ranges: [Range<UInt64>], incomplete: Bool, warnings: [String] = [], warningsKey: String = "textureWarnings",
                             read: (UInt64, Int) throws -> Data) throws -> ArtifactInspection {
        var partial = incomplete
        // Preserve report order and hash only complete regions after validation.
        var budget: UInt64 = 64 * 1024 * 1024
        var available = [GPUAssetRegion]()
        var hashes = [String]()
        for (row, range) in zip(regions, ranges) {
            try Task.checkCancellation()
            let length = range.upperBound - range.lowerBound
            guard length <= budget else {
                hashes.append(row + " sha256=skipped(byteLimit)")
                partial = true
                continue
            }
            budget -= length
            var digest = SHA256()
            var cursor = range.lowerBound
            while cursor < range.upperBound {
                try Task.checkCancellation()
                let count = min(range.upperBound - cursor, 256 * 1024)
                digest.update(data: try read(cursor, Int(count)))
                cursor += count
            }
            let checksum = digest.finalize()
            if length > 0 {
                available.append(GPUAssetRegion(label: row, source: source, offset: range.lowerBound,
                                                count: Int(length), digest: checksum))
            }
            hashes.append(row + " sha256=" + checksum.map { String(format: "%02x", $0) }.joined())
        }
        var groups: [ArtifactInspection.Group] = [
            .init(key: "header", rows: facts),
            .init(key: "regions", rows: regions),
            .init(key: "regionSHA256", rows: hashes)
        ]
        if !warnings.isEmpty { groups.append(.init(key: warningsKey, rows: warnings)) }
        return ArtifactInspection(format: format, groups: groups, incomplete: partial, assetRegions: available)
    }
}
