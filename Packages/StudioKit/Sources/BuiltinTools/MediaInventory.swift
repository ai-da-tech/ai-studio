import Foundation

/// Opaque media payloads stay local. Inventory and export share the validated ranges.
struct MediaInventory {
    static let extensions = ["opus", "ogg", "xma", "xma2", "bk2", "bik2", "vkcache", "pipelinecache"]
    private let file: FileHandle
    private let size: UInt64
    private let invalid = CocoaError(.fileReadCorruptFile)
    private var facts: [String]
    private var regions = [String]()
    private var ranges = [Range<UInt64>]()
    private var partial = false

    init(_ file: FileHandle) throws {
        self.file = file
        size = try file.seekToEnd()
        facts = ["bytes = \(size)"]
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> Data {
        guard offset <= size, UInt64(count) <= size - offset else { throw invalid }
        if count == 0 { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
        return data
    }

    private func number(_ data: Data, _ offset: Int, _ length: Int = 4) throws -> Int {
        guard offset <= data.count - length else { throw invalid }
        return data[offset..<(offset + length)].reversed().reduce(0) { ($0 << 8) | Int($1) }
    }

    private mutating func region(_ name: String, _ offset: UInt64, _ length: UInt64) throws {
        guard offset <= size, length <= size - offset, regions.count < 5000 else { throw invalid }
        ranges.append(offset..<(offset + length))
        regions.append("\(name) offset=\(offset) bytes=\(length)")
    }

    private mutating func extent(_ declared: UInt64) {
        let status = declared == size ? "consistent" : (declared > size ? "truncated" : "trailing-bytes")
        facts += ["declaredBytes = \(declared)", "extentCheck = \(status)"]
        if declared != size { partial = true }
    }

    mutating func inspect(_ url: URL) throws -> ArtifactInspection {
        let header = try read(0, Int(min(48, size)))
        let format: String
        if header.starts(with: "OggS".utf8) {
            format = "Ogg Opus"
            try opus()
        } else if header.starts(with: "RIFF".utf8) {
            format = "RIFF/XMA2"
            try xma(header)
        } else if header.starts(with: "KB2".utf8) {
            format = "Bink 2"
            try bink(header)
        } else {
            guard header.count >= 32, try number(header, 0) == 32, try number(header, 4) == 1 else { throw invalid }
            format = "Vulkan pipeline cache"
            let uuid = header[16..<32].map { String(format: "%02x", $0) }.joined()
            facts += ["headerSize = 32", "headerVersion = 1", "vendorID = \(try number(header, 8))",
                      "deviceID = \(try number(header, 12))", "pipelineCacheUUID = \(uuid)",
                      "opaqueBytes = \(size - 32)", "extentCheck = consistent"]
            try region("header.bin", 0, 32)
            if size > 32 { try region("opaque.bin", 32, size - 32) }
        }
        return try GPUAssetInspection.regionReport(format: format, source: url, facts: facts, regions: regions,
                                                   ranges: ranges, incomplete: partial, read: read)
    }

    private mutating func xma(_ header: Data) throws {
        guard header.count >= 12, header[8..<12].elementsEqual("WAVE".utf8) else { throw invalid }
        let end = UInt64(try number(header, 4)) + 8
        extent(end)
        var offset: UInt64 = 12
        var found = false
        while offset < end {
            try Task.checkCancellation()
            guard regions.count < 5000, end - offset >= 8, offset <= size, size - offset >= 8 else {
                partial = true
                break
            }
            let chunk = try read(offset, 8)
            let id = String(decoding: chunk.prefix(4), as: UTF8.self)
            let length = UInt64(try number(chunk, 4))
            offset += 8
            guard length <= end - offset, length <= size - offset else {
                facts.append("invalidChunk = \(id.debugDescription) offset=\(offset) bytes=\(length)")
                partial = true
                break
            }
            if !found, id == "data" { throw invalid }
            if !found, id == "fmt " {
                let fmt = try read(offset, Int(min(length, 52)))
                guard try number(fmt, 0, 2) == 0x166 else { throw invalid }
                found = true
                let fields = [("channels", 2, 2), ("sampleRate", 4, 4), ("blockAlign", 12, 2),
                              ("bitsPerSample", 14, 2), ("extraBytes", 16, 2), ("streams", 18, 2),
                              ("channelMask", 20, 4), ("samplesEncoded", 24, 4), ("bytesPerBlock", 28, 4),
                              ("playBegin", 32, 4), ("playLength", 36, 4), ("loopBegin", 40, 4),
                              ("loopLength", 44, 4), ("loopCount", 48, 1), ("encoderVersion", 49, 1), ("blocks", 50, 2)]
                for (name, start, width) in fields where start + width <= fmt.count {
                    facts.append("\(name) = \(try number(fmt, start, width))")
                }
                if fmt.count < 16 { partial = true }
                if fmt.count >= 18, try number(fmt, 16, 2) + 18 > length {
                    facts.append("extraBytesExceedChunk")
                    partial = true
                }
            }
            try region("chunk=\(regions.count) id=\(id.debugDescription)", offset, length)
            offset += length + length % 2
            if offset > end { partial = true }
        }
        guard found else { throw invalid }
    }

    private mutating func bink(_ header: Data) throws {
        guard header.count >= 44, (97...122).contains(header[3]) else { throw invalid }
        let end = UInt64(try number(header, 4)) + 8
        extent(end)
        let revision = header[3]
        let frames = try number(header, 8), largest = try number(header, 12)
        let width = try number(header, 20), height = try number(header, 24)
        let numerator = try number(header, 28), denominator = try number(header, 32)
        let flags = try number(header, 36), tracks = try number(header, 40)
        guard tracks <= 256 else { throw invalid }
        facts += ["revision = \(UnicodeScalar(revision))", "frames = \(frames)", "largestFrame = \(largest)",
                  "width = \(width)", "height = \(height)", "frameRate = \(numerator)/\(denominator)",
                  "videoFlags = \(flags)", "audioTracks = \(tracks)"]
        if [frames, width, height, numerator, denominator].contains(0) { partial = true }
        guard [97, 100, 102, 103, 104, 105, 106, 107].contains(revision), flags & 0x10004 == 0 else {
            partial = true
            return
        }
        let base: UInt64 = revision >= 105 ? 48 : 44
        let table = base + UInt64(tracks * 12)
        let length = UInt64(frames + 1) * 4
        guard table <= min(size, end), length <= min(size, end) - table else { partial = true; return }
        let data = try read(base, tracks * 12)
        for index in 0..<tracks {
            let start = 4 * (tracks + index)
            let maximum = try number(data, 4 * index), rate = try number(data, start, 2)
            let options = try number(data, start + 2, 2), id = try number(data, start + 4 * tracks)
            facts.append("track=\(index) maxDecoded=\(maximum) sampleRate=\(rate) flags=\(options) id=\(id)")
        }
        try region("frame-offsets.bin", table, length)
        let remaining = end - table - length
        if largest > remaining { partial = true }
        if remaining > 0, end <= size { try region("frames.bin", table + length, remaining) }
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value) << 24
        for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80000000 == 0 ? 0 : 0x04c11db7) }
        return crc
    }

    private mutating func opus() throws {
        var offset: UInt64 = 0
        var serial: Int?, sequence: Int?
        var packet = Data()
        var identified = false
        while offset < size, regions.count < 512, offset < 8 * 1024 * 1024 {
            try Task.checkCancellation()
            guard size - offset >= 27 else { break }
            let header = try read(offset, 27)
            guard header.starts(with: "OggS".utf8), header[4] == 0 else { break }
            let count = Int(header[26])
            guard size - offset >= 27 + UInt64(count) else { break }
            let lacing = try read(offset + 27, count)
            let length = 27 + count + lacing.reduce(0) { $0 + Int($1) }
            guard size - offset >= UInt64(length) else { break }
            let page = try read(offset, length)
            let stream = try number(header, 14), index = try number(header, 18)
            var crc: UInt32 = 0
            for (position, byte) in page.enumerated() {
                let value: UInt8 = (22...25).contains(position) ? 0 : byte
                crc = crc << 8 ^ Self.crcTable[Int(crc >> 24) ^ Int(value)]
            }
            let valid = Int(crc) == (try number(header, 22))
            if !valid { partial = true }
            try region("page=\(regions.count) serial=\(stream) sequence=\(index) crcValid=\(valid)", offset, UInt64(length))
            offset += UInt64(length)
            if serial == nil {
                serial = stream
                if header[5] & 2 == 0 { partial = true }
            }
            guard serial == stream else { partial = true; continue }
            if let sequence, index != (sequence + 1) & 0xffff_ffff { break }
            sequence = index
            guard (header[5] & 1 != 0) == !packet.isEmpty else { break }
            var cursor = 27 + count
            for (segment, value) in lacing.enumerated() {
                let next = cursor + Int(value)
                packet.append(page[cursor..<next])
                cursor = next
                if value == 255 { continue }
                if segment + 1 != count { partial = true }
                if !identified {
                    try opusHead(packet)
                    identified = true
                    packet.removeAll()
                } else {
                    guard packet.starts(with: "OpusTags".utf8) else {
                        facts.append("opusTags = missing")
                        partial = true
                        return
                    }
                    do {
                        try opusTags(packet)
                    } catch {
                        facts.append("opusTags = truncated")
                        partial = true
                        return
                    }
                    if offset < size { try region("audio.bin", offset, size - offset) }
                    return
                }
            }
        }
        guard identified else { throw invalid }
        facts.append("opusTags = incomplete")
        partial = true
    }

    private mutating func opusHead(_ data: Data) throws {
        guard data.count >= 19, data.starts(with: "OpusHead".utf8), data[8] <= 15, data[9] > 0 else { throw invalid }
        let channels = Int(data[9]), family = data[18]
        let gain = Int16(truncatingIfNeeded: try number(data, 16, 2))
        facts += ["version = \(data[8])", "channels = \(channels)", "preSkip = \(try number(data, 10, 2))",
                  "sampleRate = \(try number(data, 12))", "outputGain = \(gain)", "mappingFamily = \(family)"]
        if [1, 2, 255].contains(family) {
            guard data.count >= 21 + channels else { throw invalid }
            facts += ["streams = \(data[19])", "coupledStreams = \(data[20])",
                      "channelMap = \(Array(data[21..<(21 + channels)]))"]
        } else if family != 0 || channels > 2 {
            partial = true
        }
    }

    private mutating func opusTags(_ data: Data) throws {
        var cursor = 8
        func field() throws -> Data {
            let length = try number(data, cursor)
            cursor += 4
            guard length <= data.count - cursor else { throw invalid }
            defer { cursor += length }
            return data[cursor..<(cursor + length)]
        }
        let vendor = try field()
        if let name = String(data: vendor, encoding: .utf8) {
            if vendor.count <= 4096 { facts.append("vendor = \(name.debugDescription)") }
            else { facts.append("vendorBytes = \(vendor.count)") }
        } else { partial = true }
        let count = try number(data, cursor)
        cursor += 4
        facts.append("comments = \(count)")
        guard count <= 100_000 else { partial = true; return }
        for index in 0..<count {
            if String(data: try field(), encoding: .utf8) == nil {
                facts.append("invalidComment = \(index + 1)")
                partial = true
                return
            }
        }
    }
}
