import Foundation

/// Only fixed-size record headers are read. Addresses and packet data stay out of reports.
struct CaptureInventory {
    static let extensions = ["pcap", "pcapng"]
    private let file: FileHandle
    private let size: UInt64
    private let invalid = CocoaError(.fileReadCorruptFile)
    private var little = false
    private var rows = [String]()
    private var captured: UInt64 = 0
    private var original: UInt64 = 0
    private var shortened = 0
    private var skipped = 0
    private var links = [UInt64: Int]()
    private var sections = 0

    init(_ file: FileHandle) throws {
        self.file = file
        size = try file.seekToEnd()
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> Data {
        guard offset <= size, UInt64(count) <= size - offset else { throw invalid }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
        return data
    }

    private func number(_ bytes: Data, _ start: Int, _ width: Int = 4) -> UInt64 {
        let field = bytes[start..<(start + width)]
        if little { return field.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        return field.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private mutating func record(_ offset: UInt64, _ link: UInt64, _ limit: UInt64,
                                 _ count: UInt64, _ length: UInt64, _ time: String) throws {
        guard count <= length, limit == 0 || count <= limit else { throw invalid }
        captured += count
        original += length
        if count < length { shortened += 1 }
        links[link, default: 0] += 1
        rows.append("offset=\(offset) link=\(link) captured=\(count) original=\(length) \(time)")
    }

    mutating func inspect() throws -> ArtifactInspection {
        let magic = [UInt8](try read(0, 4))
        let ng = magic == [10, 13, 13, 10]
        let end = try ng ? blocks() : packets(magic)
        let facts = ["bytes = \(size)", "sections = \(sections)", "packets = \(rows.count)",
                     "capturedBytes = \(captured)", "originalBytes = \(original)", "shortened = \(shortened)",
                     "skippedBlocks = \(skipped)", "scannedBytes = \(end)", "scope = packet headers only"]
        let counts = links.keys.sorted().map { "link=\($0) packets=\(links[$0, default: 0])" }
        return ArtifactInspection(format: ng ? "PCAPNG" : "PCAP", groups: [
            .init(key: "header", rows: facts), .init(key: "linkTypes", rows: counts),
            .init(key: "packets", rows: rows)
        ], incomplete: end != size || skipped > 0)
    }

    private mutating func packets(_ magic: [UInt8]) throws -> UInt64 {
        let nanos: Bool
        switch magic {
        case [0xd4, 0xc3, 0xb2, 0xa1]: little = true; nanos = false
        case [0xa1, 0xb2, 0xc3, 0xd4]: nanos = false
        case [0x4d, 0x3c, 0xb2, 0xa1]: little = true; nanos = true
        case [0xa1, 0xb2, 0x3c, 0x4d]: nanos = true
        default: throw invalid
        }
        let header = try read(0, 24)
        let limit = number(header, 16), link = number(header, 20) & 0xffff
        guard number(header, 4, 2) == 2, number(header, 6, 2) == 4, limit > 0 else { throw invalid }
        sections = 1
        var offset: UInt64 = 24
        while offset < size && rows.count < 5000 {
            try Task.checkCancellation()
            let data = try read(offset, 16)
            let count = number(data, 8), fraction = number(data, 4)
            guard count <= size - offset - 16, fraction < (nanos ? 1_000_000_000 : 1_000_000) else { throw invalid }
            let time = "seconds=\(number(data, 0)) \(nanos ? "ns" : "us")=\(fraction)"
            try record(offset, link, limit, count, number(data, 12), time)
            offset += 16 + count
        }
        return offset
    }

    private mutating func blocks() throws -> UInt64 {
        var offset: UInt64 = 0
        var interfaces = [(link: UInt64, limit: UInt64)]()
        for _ in 0..<10000 {
            if offset == size || rows.count == 5000 { break }
            try Task.checkCancellation()
            let prefix = try read(offset, 12)
            let type = number(prefix, 0)
            if type == 0x0a0d0d0a {
                switch Array(prefix.suffix(4)) {
                case [0x4d, 0x3c, 0x2b, 0x1a]: little = true
                case [0x1a, 0x2b, 0x3c, 0x4d]: little = false
                default: throw invalid
                }
            }
            let length = number(prefix, 4)
            guard length >= 12, length % 4 == 0, length <= size - offset,
                  number(try read(offset + length - 4, 4), 0) == length else { throw invalid }
            switch type {
            case 0x0a0d0d0a:
                guard length >= 28, number(try read(offset + 12, 2), 0, 2) == 1 else { throw invalid }
                sections += 1
                interfaces.removeAll()
            case 1:
                guard length >= 20 else { throw invalid }
                let data = try read(offset + 8, 8)
                interfaces.append((number(data, 0, 2), number(data, 4)))
            case 6, 2:
                guard length >= 32 else { throw invalid }
                let data = try read(offset + 8, 20)
                let id = Int(number(data, 0, type == 6 ? 4 : 2))
                let count = number(data, 12)
                guard interfaces.indices.contains(id), count <= length - 32 else { throw invalid }
                let device = interfaces[id]
                let ticks = number(data, 4) << 32 | number(data, 8)
                try record(offset, device.link, device.limit, count, number(data, 16),
                           "section=\(sections) interface=\(id) ticks=\(ticks)")
            case 3:
                guard length >= 16, let device = interfaces.first else { throw invalid }
                let original = number(prefix, 8)
                let count = device.limit == 0 ? original : min(device.limit, original)
                guard (count + 3) / 4 * 4 == length - 16 else { throw invalid }
                try record(offset, device.link, device.limit, count, original,
                           "section=\(sections) interface=0 timestamp=absent")
            default:
                skipped += 1
            }
            offset += length
        }
        return offset
    }
}
