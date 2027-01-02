import Compression
import CryptoKit
import Foundation

/// All paths and link targets are display metadata. Reads address only the supplied file.
struct OfflineImage {
    let file: FileHandle
    let size: UInt64
    private let invalid = CocoaError(.fileReadCorruptFile)

    init(_ file: FileHandle) throws {
        self.file = file
        size = try file.seekToEnd()
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> Data {
        guard offset <= size, UInt64(count) <= size - offset else { throw invalid }
        if count == 0 { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
        return data
    }

    func playStation(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 2048)
        guard header.starts(with: "PS-X EXE".utf8) else { throw invalid }
        func word(_ index: Int) -> UInt64 {
            header[index..<(index + 4)].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let length = word(28), base = word(48), declared = 2048 + length
        let stack = base == 0 ? "null" : String((base + word(52)) & 0xffff_ffff)
        let marker = String(decoding: header.dropFirst(76).prefix { $0 != 0 }.map {
            (32...126).contains($0) ? $0 : 63
        }, as: UTF8.self)
        let reserved = (56..<76).filter { header[$0] != 0 }
        var facts = ["bytes = \(size)", "declaredBytes = \(declared)", "sizeAgrees = \(size == declared)",
                     "initialPC = \(word(16))", "initialGP = \(word(20))", "initialSP = \(stack)",
                     "stackBase = \(base)", "stackOffset = \(word(52))", "regionMarker = \(marker.debugDescription)"]
        for (index, key) in [(24, "text"), (32, "data"), (40, "bss")] {
            facts += ["\(key)Address = \(word(index))", "\(key)Bytes = \(word(index + 4))"]
        }
        if let first = reserved.first { facts.append("reservedNonzero = \(reserved.count) firstOffset=\(first)") }
        if length % 2048 != 0 { facts.append("unalignedTextSize") }
        var regions = ["header.bin offset=0 bytes=2048"]
        var ranges: [Range<UInt64>] = [0..<2048]
        let end = min(size, declared)
        if end > 2048 {
            regions.append("text.bin offset=2048 bytes=\(end - 2048) loadAddress=\(word(24))")
            ranges.append(2048..<end)
        }
        return try GPUAssetInspection.regionReport(format: "PS-X EXE", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: size != declared || !reserved.isEmpty || length % 2048 != 0,
            read: read)
    }

    func romfs(_ source: URL) throws -> ArtifactInspection {
        let superblock = try read(0, 16)
        guard superblock.starts(with: "-rom1fs-".utf8) else { throw invalid }
        func word(_ data: Data, _ at: Int) -> UInt64 {
            data[at..<(at + 4)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        func sum(_ data: Data) -> UInt64 {
            stride(from: 0, to: data.count - data.count % 4, by: 4).reduce(UInt64(0)) {
                ($0 + word(data, $1)) & 0xffff_ffff
            }
        }
        func display(_ data: Data) -> String {
            String(data: data, encoding: .utf8)?.debugDescription ??
                "hex:" + data.map { String(format: "%02x", $0) }.joined()
        }
        let declared = word(superblock, 8), end = min(declared, size)
        guard end >= 48 else { throw invalid }
        let window = min(512, declared)
        let checksum = try read(0, Int(min(window, size)))
        let valid = window <= size && window % 4 == 0 && sum(checksum) == 0
        var partial = !valid || declared > size
        if size > declared {
            let aligned = (declared + 1023) & ~UInt64(1023)
            if size != aligned { partial = true }
            else if try read(declared, Int(size - declared)).contains(where: { $0 != 0 }) { partial = true }
        }
        func name(_ offset: UInt64) throws -> (Data, UInt64) {
            guard offset < end else { throw invalid }
            let buffer = try read(offset, Int(min(256, end - offset)))
            guard let zero = buffer.firstIndex(of: 0) else { throw invalid }
            let length = (zero + 16) & ~15
            guard length <= buffer.count else { throw invalid }
            if buffer[zero..<length].contains(where: { $0 != 0 }) { partial = true }
            return (buffer.prefix(zero), offset + UInt64(length))
        }
        let (volume, root) = try name(16)
        guard root <= end - 16 else { throw invalid }
        var facts = ["volume = \(display(volume))", "bytes = \(size)", "declaredBytes = \(declared)",
                     "firstHeaderOffset = \(root)", "superblockChecksum = \(word(superblock, 12))",
                     "superblockChecksumValid = \(valid)"]
        var entries = [String](), regions = [String](), ranges = [Range<UInt64>]()
        var seen = Set<UInt64>(), pending: [(UInt64, String, Bool)] = [(root, "", true)]
        var counts = Array(repeating: 0, count: 8), failures = 0, budget = 1024 * 1024
        let kinds = ["hardlink", "directory", "file", "symlink", "block", "character", "socket", "fifo"]
        while let (offset, parent, isRoot) = pending.popLast() {
            try Task.checkCancellation()
            guard seen.count < 5000, budget > 0 else { partial = true; break }
            guard offset >= root, offset % 16 == 0, offset <= end - 16, seen.insert(offset).inserted else {
                partial = true
                continue
            }
            let header = try read(offset, 16)
            let flags = word(header, 0), next = flags & ~UInt64(15), kind = Int(flags & 7)
            let spec = word(header, 4), length = word(header, 8)
            let (raw, start) = try name(offset + 16)
            let checked = sum(try read(offset, Int(start - offset))) == 0
            if !checked { failures += 1; partial = true }
            if isRoot && kind == 0 { pending.append((spec, "", true)); continue }
            if isRoot && kind == 1 {
                if spec == offset {
                    if next != 0 { pending.append((next, "", false)) }
                } else if spec != 0 { pending.append((spec, "", false)) }
                continue
            }
            if next != 0 { pending.append((next, parent, false)) }
            if raw == Data(".".utf8) || raw == Data("..".utf8) { continue }
            let path = parent + "/" + display(raw)
            guard path.utf8.count <= 4096 else { partial = true; continue }
            counts[kind] += 1
            var row = "path=\(path) type=\(kinds[kind]) header=\(offset) checksumValid=\(checked) spec=\(spec)"
            switch kind {
            case 1:
                if spec != 0 { pending.append((spec, path, false)) }
            case 2, 3:
                row += " offset=\(start) bytes=\(length) executable=\(flags & 8 != 0)"
                if length > end - start {
                    partial = true
                    row += " truncated"
                } else if kind == 2 {
                    regions.append(row)
                    ranges.append(start..<(start + length))
                } else if length <= 4096 {
                    row += " target=\(display(try read(start, Int(length))))"
                } else { partial = true }
            default: partial = true
            }
            budget -= row.utf8.count
            entries.append(row)
        }
        facts += ["invalidHeaderChecksums = \(failures)", "directories = \(counts[1])", "files = \(counts[2])",
                  "symlinks = \(counts[3])", "hardlinks = \(counts[0])", "specialNodes = \(counts[4...].reduce(0, +))"]
        let report = try GPUAssetInspection.regionReport(format: "Linux romfs", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: partial, read: read)
        return ArtifactInspection(format: report.format, groups: report.groups + [.init(key: "members", rows: entries)],
                                  incomplete: report.incomplete, assetRegions: report.assetRegions)
    }
}

extension OfflineImage {
    func nintendoDS(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 512)
        func number(_ data: Data, _ start: Int, _ length: Int = 4) -> Int {
            data[start..<(start + length)].reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        func word(_ start: Int) -> Int { number(header, start) }
        func text(_ start: Int, _ count: Int) -> String {
            String(decoding: header[start..<(start + count)].prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces).debugDescription
        }
        func crc(_ range: Range<Int>) -> Int {
            var value: UInt16 = 0xffff
            for byte in header[range] {
                value ^= UInt16(byte)
                for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xa001) }
            }
            return Int(value)
        }
        let logo = crc(0xc0..<0x15c), checksum = crc(0..<0x15e)
        let storedLogo = number(header, 0x15c, 2), storedHeader = number(header, 0x15e, 2)
        var partial = logo != storedLogo || checksum != storedHeader || ![0, 2, 3].contains(header[18])
        var facts = ["bytes = \(size)", "title = \(text(0, 12))", "gameCode = \(text(12, 4))",
                     "maker = \(text(16, 2))", "unitCode = \(header[18])", "deviceCapacity = \(header[20])",
                     "version = \(header[30])", "usedROMBytes = \(word(128))", "headerBytes = \(word(132))",
                     "logoCRC = \(storedLogo) computed=\(logo)", "headerCRC = \(storedHeader) computed=\(checksum)",
                     "headerChecksumValid = \(storedHeader == checksum)"]
        var regions = [String](), ranges = [Range<UInt64>]()
        func add(_ label: String, _ start: Int, _ length: Int) {
            guard start >= 512, length >= 0, UInt64(start + length) <= size, regions.count < 5000 else {
                partial = true
                return
            }
            regions.append("\(label) offset=\(start) bytes=\(length)")
            ranges.append(UInt64(start)..<UInt64(start + length))
        }
        for (cpu, base) in [("arm9", 32), ("arm7", 48)] {
            let start = word(base), length = word(base + 12)
            guard start >= 512, length > 0, UInt64(start + length) <= size else { throw invalid }
            facts += ["\(cpu)Offset = \(start)", "\(cpu)Bytes = \(length)",
                      "\(cpu)Entry = \(word(base + 4))", "\(cpu)Load = \(word(base + 8))"]
            add(cpu + ".bin", start, length)
        }
        let banner = word(104)
        facts.append("bannerOffset = \(banner)")
        if banner != 0 {
            if banner >= 512, UInt64(banner + 2) <= size {
                let version = number(try read(UInt64(banner), 2), 0, 2)
                if let length = [1: 0x840, 2: 0x940, 3: 0xa40, 0x103: 0x23c0][version] {
                    add("banner.bin", banner, length)
                } else { partial = true }
            } else { partial = true }
        }
        func table(_ key: String, _ base: Int, _ limit: Int) throws -> Data {
            let start = word(base), length = word(base + 4)
            facts += ["\(key)Offset = \(start)", "\(key)Bytes = \(length)"]
            if length == 0 { return Data() }
            guard start >= 512, length <= limit, UInt64(start + length) <= size else {
                partial = true
                return Data()
            }
            return try read(UInt64(start), length)
        }
        let fat = try table("fat", 72, 5000 * 8)
        let count = fat.count / 8
        facts.append("fileCount = \(count)")
        if fat.count % 8 != 0 { partial = true }
        var used = Set<Int>()
        func member(_ id: Int, _ label: String) {
            guard id < count else { partial = true; return }
            used.insert(id)
            let start = number(fat, id * 8), end = number(fat, id * 8 + 4)
            add("\(label) fileID=\(id)", start, end - start)
        }
        for (cpu, base) in [("arm9", 80), ("arm7", 88)] {
            let data = try table(cpu + "Overlay", base, 5000 * 32)
            if data.count % 32 != 0 { partial = true }
            facts.append("\(cpu)OverlayCount = \(data.count / 32)")
            for index in 0..<(data.count / 32) {
                let start = index * 32
                var row = "overlay cpu=\(cpu) id=\(number(data, start))"
                for (i, key) in ["ram", "ramBytes", "bssBytes", "initStart", "initEnd"].enumerated() {
                    row += " \(key)=\(number(data, start + 4 * (i + 1)))"
                }
                row += " flags=\(number(data, start + 28))"
                member(number(data, start + 24), row)
            }
        }
        let fnt = try table("fnt", 64, 1024 * 1024)
        var directories = Set<Int>(), budget = 1024 * 1024
        if !fnt.isEmpty {
            let total = fnt.count >= 8 ? number(fnt, 6, 2) : 0
            var pending = [(0, "data")]
            if total == 0 || total > 4096 || total * 8 > fnt.count {
                partial = true
                pending.removeAll()
            }
            var records = 0
            while let (id, parent) = pending.popLast() {
                try Task.checkCancellation()
                guard id >= 0, id < total, directories.insert(id).inserted else { partial = true; continue }
                var cursor = number(fnt, id * 8), fileID = number(fnt, id * 8 + 4, 2)
                guard cursor >= total * 8 else { partial = true; continue }
                while true {
                    guard cursor < fnt.count, records < 5000, budget > 0 else { partial = true; break }
                    let tag = Int(fnt[cursor])
                    cursor += 1
                    if tag == 0 { break }
                    records += 1
                    let length = tag & 127
                    guard length > 0, length <= fnt.count - cursor else { partial = true; break }
                    let part = String(decoding: fnt[cursor..<(cursor + length)], as: UTF8.self)
                    cursor += length
                    let path = parent + "/" + part
                    budget -= path.utf8.count
                    guard path.utf8.count <= 4096 else { partial = true; break }
                    if tag & 128 != 0 {
                        guard fnt.count - cursor >= 2 else { partial = true; break }
                        pending.append((number(fnt, cursor, 2) - 0xf000, path))
                        cursor += 2
                    } else {
                        member(fileID, "path=" + path.debugDescription)
                        fileID += 1
                    }
                }
            }
        }
        facts.append("directories = \(directories.count)")
        for id in 0..<count where !used.contains(id) { member(id, "fat/\(id).bin") }
        return try GPUAssetInspection.regionReport(format: "Nintendo DS", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: partial, read: read)
    }
}

extension OfflineImage {
    static let linuxExtensions = ["ext2", "ext3", "ext4", "erofs"]

    func linuxVolume(_ source: URL) throws -> ArtifactInspection {
        let header = try read(1024, 128)
        func value(_ offset: Int, _ width: Int = 4) -> UInt64 {
            header[offset..<(offset + width)].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let format: String
        let blocks: UInt64
        let shift: UInt64
        let uuidOffset: Int
        let length: UInt64
        var facts = ["bytes = \(size)", "scope = superblock only"]
        if value(0) == 0xe0f5e1e2 {
            format = "Linux EROFS"
            shift = value(12, 1)
            guard (9...16).contains(shift) else { throw invalid }
            blocks = value(36)
            uuidOffset = 48
            length = 128 + value(13, 1) * 16
            guard length <= size - 1024 else { throw invalid }
            facts += ["rootNID = \(value(14, 2))", "inodes = \(value(16, 8))",
                      "metadataBlock = \(value(40))", "xattrBlock = \(value(44))",
                      "compatibleFeatures = \(value(8))", "incompatibleFeatures = \(value(80))"]
        } else {
            guard value(56, 2) == 0xef53 else { throw invalid }
            format = "Linux ext2/ext3/ext4"
            shift = 10 + value(24)
            guard shift <= 16 else { throw invalid }
            let compat = value(92), incompat = value(96)
            let wide = incompat & 0x80 != 0
            let high = wide ? try read(1024 + 0x150, 4).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } : 0
            blocks = value(4) | (high << 32)
            uuidOffset = 104
            length = 1024
            guard size >= 2048 else { throw invalid }
            let inodeSize = value(76) == 0 ? 128 : value(88, 2)
            let perGroup = value(32), first = value(20)
            guard inodeSize >= 128, inodeSize.nonzeroBitCount == 1, inodeSize <= 1 << shift,
                  perGroup > 0, first < blocks else { throw invalid }
            facts += ["inodes = \(value(0))", "inodeBytes = \(inodeSize)", "blocksPerGroup = \(perGroup)",
                      "groups = \(1 + (blocks - first - 1) / perGroup)", "inodesPerGroup = \(value(40))",
                      "journal = \(compat & 4 != 0)", "extents = \(incompat & 64 != 0)",
                      "64bit = \(wide)", "compatibleFeatures = \(compat)", "incompatibleFeatures = \(incompat)",
                      "readOnlyFeatures = \(value(100))"]
        }
        guard blocks > 0, blocks <= UInt64.max >> shift else { throw invalid }
        let declared = blocks << shift
        guard declared >= 1024 + length else { throw invalid }
        let uuid = header[uuidOffset..<(uuidOffset + 16)].map { String(format: "%02x", $0) }.joined()
        // The ext volume label ends at byte 136, beyond the common 128-byte header.
        let labelBytes = try read(UInt64(1024 + uuidOffset + 16), 16)
        let label = String(decoding: labelBytes.prefix { $0 != 0 }, as: UTF8.self)
        facts += ["uuid = \(uuid)", "label = \(label.debugDescription)", "blocks = \(blocks)",
                  "blockBytes = \(UInt64(1) << shift)", "declaredBytes = \(declared)",
                  "extentCheck = \(declared == size ? "consistent" : (declared > size ? "truncated" : "trailing-bytes"))"]
        return try GPUAssetInspection.regionReport(format: format, source: source, facts: facts,
            regions: ["superblock.bin offset=1024 bytes=\(length)"], ranges: [1024..<(1024 + length)],
            incomplete: declared != size, read: read)
    }
}

extension OfflineImage {
    /// Read the main file only. Opening a database connection can access sidecars.
    func sqliteHeader(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 100)
        guard header.starts(with: "SQLite format 3\0".utf8) else { throw invalid }
        func word(_ index: Int, _ width: Int = 4) -> UInt64 {
            header[index..<(index + width)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let encoded = word(16, 2)
        let page = encoded == 1 ? 65536 : encoded
        guard (512...65536).contains(page), page.nonzeroBitCount == 1,
              page - word(20, 1) >= 480, (1...2).contains(header[18]), (1...2).contains(header[19]),
              header[21...23].elementsEqual([64, 32, 32]), word(56) <= 3 else { throw invalid }
        let pages = word(28)
        let validCount = pages != 0 && word(24) == word(92)
        let wal = header[18] == 2 || header[19] == 2
        let encoding = ["unset", "UTF-8", "UTF-16LE", "UTF-16BE"][Int(word(56))]
        var facts = ["scope = main file header only", "bytes = \(size)", "pageBytes = \(page)",
                     "completePages = \(size / page)", "headerPages = \(pages)", "pageCountValid = \(validCount)",
                     "walFormat = \(wal)", "encoding = \(encoding)", "schemaCookie = \(word(40))",
                     "schemaFormat = \(word(44))", "freePages = \(word(36))", "firstFreelistPage = \(word(32))",
                     "userVersion = \(Int32(bitPattern: UInt32(word(60))))", "applicationID = \(word(68))",
                     "sqliteVersion = \(word(96))"]
        if validCount { facts.append("declaredBytes = \(pages * page)") }
        let partial = size % page != 0 || (validCount && pages * page != size)
        return try GPUAssetInspection.regionReport(format: "SQLite 3", source: source, facts: facts,
            regions: ["header.bin offset=0 bytes=100"], ranges: [0..<100], incomplete: partial,
            warnings: wal ? ["WAL not read. Main file may omit recent changes."] : [], warningsKey: "warnings", read: read)
    }
}

extension OfflineImage {
    /// Walk physical chunks, including wrapped logs. Never interpret BinXML payloads.
    func eventLog() throws -> ArtifactInspection {
        func field(_ data: Data, _ offset: Int, _ width: Int) -> UInt64 {
            data[offset..<(offset + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        let header = try read(0, 4096)
        guard header.starts(with: "ElfFile\0".utf8), field(header, 32, 4) == 128,
              field(header, 38, 2) == 3, field(header, 40, 2) == 4096 else { throw invalid }
        let declared = field(header, 42, 2)
        let available = (size - 4096) / 65536
        var rows = [String]()
        var chunks: UInt64 = 0
        var empty = 0
        var partial = (size - 4096) % 65536 != 0 || declared != available
        while chunks < min(available, 1024) && rows.count < 5000 {
            try Task.checkCancellation()
            let base = 4096 + chunks * 65536
            let block = try read(base, 65536)
            chunks += 1
            if block.allSatisfy({ $0 == 0 }) {
                empty += 1
                continue
            }
            guard block.starts(with: "ElfChnk\0".utf8), field(block, 40, 4) == 128 else { throw invalid }
            let end = Int(field(block, 48, 4))
            guard (512...65536).contains(end), end % 8 == 0 else { throw invalid }
            var cursor = 512
            while cursor < end && rows.count < 5000 {
                guard end - cursor >= 32, field(block, cursor, 4) == 0x2a2a else { throw invalid }
                let length = Int(field(block, cursor + 4, 4))
                guard length >= 32, length % 8 == 0, length <= end - cursor,
                      field(block, cursor + length - 4, 4) == UInt64(length) else { throw invalid }
                let id = field(block, cursor + 8, 8)
                let time = field(block, cursor + 16, 8)
                rows.append("offset=\(base + UInt64(cursor)) id=\(id) filetime=\(time) bytes=\(length)")
                cursor += length
            }
            if cursor < end { partial = true }
        }
        let facts = ["scope = physical record headers only", "declaredChunks = \(declared)",
                     "scannedChunks = \(chunks)", "zeroChunks = \(empty)", "records = \(rows.count)",
                     "nextRecordID = \(field(header, 24, 8))", "flags = \(field(header, 120, 4))",
                     "checksums = unverified"]
        return ArtifactInspection(format: "Windows EVTX", groups: [
            .init(key: "header", rows: facts), .init(key: "records", rows: rows)
        ], incomplete: partial || chunks < available)
    }
}

extension OfflineImage {
    func pef(_ source: URL) throws -> ArtifactInspection {
        func big(_ data: Data, _ offset: Int, _ width: Int = 4) -> UInt64 {
            data[offset..<(offset + width)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        let header = try read(0, 40)
        let cpu = String(decoding: header[8..<12], as: UTF8.self)
        let count = big(header, 32, 2), instantiated = big(header, 34, 2)
        guard header.starts(with: "Joy!peff".utf8), ["pwpc", "m68k"].contains(cpu),
              big(header, 12) == 1, (1...4096).contains(count), instantiated <= count else { throw invalid }
        let tableEnd = 40 + count * 28
        let table = try read(40, Int(count * 28))
        var ranges = [Range<UInt64>]()
        var regions = [String]()
        var facts = ["architecture = \(cpu)", "sections = \(count)", "instantiated = \(instantiated)",
                     "timestamp1904 = \(big(header, 16))", "currentVersion = \(big(header, 28))"]
        for index in 0..<Int(count) {
            try Task.checkCancellation()
            let base = index * 28
            let total = big(table, base + 8), unpacked = big(table, base + 12)
            let packed = big(table, base + 16), offset = big(table, base + 20)
            guard unpacked <= total, offset <= size, packed <= size - offset,
                  packed == 0 || offset >= tableEnd else { throw invalid }
            facts.append("section=\(index) kind=\(table[base + 24]) address=\(big(table, base + 4)) total=\(total) unpacked=\(unpacked) packed=\(packed)")
            if packed > 0 {
                ranges.append(offset..<(offset + packed))
                regions.append("section-\(index).bin offset=\(offset) bytes=\(packed)")
            }
        }
        var end = tableEnd
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound >= end else { throw invalid }
            end = range.upperBound
        }
        return try GPUAssetInspection.regionReport(format: "Classic Mac PEF", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: false, read: read)
    }

    func lua(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, Int(min(size, 40)))
        guard header.count >= 12, header.starts(with: [0x1b, 76, 117, 97]),
              (0x51...0x54).contains(header[4]), header[5] == 0 else { throw invalid }
        let version = header[4]
        let tail: [UInt8] = [25, 147, 13, 10, 26, 10]
        let length: Int
        let little: Bool
        var facts = ["version = 5.\(version & 15)", "scope = chunk header only"]
        if version <= 0x52 {
            length = version == 0x51 ? 12 : 18
            guard header.count >= length, header[6] <= 1, header[11] <= 1,
                  [4, 8].contains(header[7]), [4, 8].contains(header[8]), header[9] == 4,
                  [4, 8].contains(header[10]), version == 0x51 || header[12..<18].elementsEqual(tail) else { throw invalid }
            little = header[6] == 1
            facts += ["intBytes = \(header[7])", "sizeTBytes = \(header[8])", "numberBytes = \(header[10])",
                      "integralNumbers = \(header[11] == 1)"]
        } else {
            let start = version == 0x53 ? 17 : 15
            guard header.count >= start, header[6..<12].elementsEqual(tail), header[start - 3] == 4 else { throw invalid }
            if version == 0x53 {
                guard [4, 8].contains(header[12]), [4, 8].contains(header[13]) else { throw invalid }
                facts += ["intBytes = \(header[12])", "sizeTBytes = \(header[13])"]
            }
            let integer = Int(header[start - 2]), number = Int(header[start - 1])
            length = start + integer + number
            guard [4, 8].contains(integer), [4, 8].contains(number), header.count >= length else { throw invalid }
            let marker = header[start..<(start + integer)]
            little = marker.first == 0x78
            func bits(_ bytes: Data.SubSequence) -> UInt64 {
                if little { return bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
                return bytes.reduce(0) { $0 << 8 | UInt64($1) }
            }
            let expected = number == 8 ? Double(370.5).bitPattern : UInt64(Float(370.5).bitPattern)
            guard bits(marker) == 0x5678, bits(header[(start + integer)..<length]) == expected else { throw invalid }
            facts += ["integerBytes = \(integer)", "numberBytes = \(number)"]
        }
        guard size > length else { throw invalid }
        facts += ["byteOrder = \(little ? "little" : "big")", "bodyBytes = \(size - UInt64(length))"]
        return try GPUAssetInspection.regionReport(format: "Lua chunk", source: source, facts: facts,
            regions: ["header.bin offset=0 bytes=\(length)"], ranges: [0..<UInt64(length)], incomplete: false, read: read)
    }
}

extension OfflineImage {
    /// Read the ResourceReader name index without deserializing managed objects.
    func dotNetResources() throws -> ArtifactInspection {
        guard size <= 32 * 1024 * 1024 else { throw invalid }
        let bytes = try read(0, Int(size))
        let index = try DotNetResourceSet.index(bytes)
        let facts = ["version = \(index.version)", "resources = \(index.entries.count)", "types = \(index.types)",
                     "dataOffset = \(index.dataStart)", "scope = name index only"]
        let rows = index.entries.map { entry in
            let type = index.version == 2 ? " typeCode=\(entry.code)" : ""
            return "\(entry.name.debugDescription) offset=\(entry.offset)\(type)"
        }
        var groups: [ArtifactInspection.Group] = [.init(key: "header", rows: facts), .init(key: "resources", rows: rows)]
        let baml = DotNetResourceSet.bamlRows(bytes, index: index)
        if !baml.rows.isEmpty { groups.append(.init(key: "baml", rows: baml.rows)) }
        return ArtifactInspection(format: ".NET resources", groups: groups, incomplete: baml.incomplete)
    }
}

extension OfflineImage {
    /// Restore class-file constants without transcoding modified UTF-8.
    private func expandPool(_ input: Data, size: Int, lookup: (Int) throws -> Data) throws -> Data {
        var cursor = 0, output = Data()
        func take(_ count: Int) throws -> Data {
            guard count <= input.count - cursor else { throw invalid }
            defer { cursor += count }
            return input[cursor..<(cursor + count)]
        }
        func byte() throws -> UInt8 { try take(1).first! }
        func number() throws -> Int {
            let first = Int(try byte())
            let width = first < 128 ? 4 : (first >> 5) & 3
            guard width > 0 else { throw invalid }
            return try take(width - 1).reduce(first < 128 ? first : first & 31) { $0 << 8 | Int($1) }
        }
        output = try take(10)
        let count = Int(output[8]) * 256 + Int(output[9])
        var slot = 1
        while slot < count {
            let tag = try byte()
            slot += 1
            if tag == 23 || tag == 25 {
                let template = try lookup(number())
                var value = Data()
                if tag == 23 {
                    value = template
                } else {
                    let length = try number()
                    guard length <= input.count - cursor else { throw invalid }
                    let end = cursor + length
                    for character in template {
                        value.append(character)
                        if character == 76 { // L introduces an object type.
                            let package = try lookup(number())
                            let name = try lookup(number())
                            guard cursor <= end else { throw invalid }
                            if !package.isEmpty { value.append(package); value.append(47) }
                            value.append(name)
                        }
                        guard value.count <= 65535 else { throw invalid }
                    }
                    guard cursor == end else { throw invalid }
                }
                output.append(contentsOf: [1, UInt8(value.count >> 8), UInt8(truncatingIfNeeded: value.count)])
                output.append(value)
            } else {
                output.append(tag)
                let width: Int
                switch tag {
                case 1:
                    let length = try take(2)
                    output.append(length)
                    width = length.reduce(0) { $0 * 256 + Int($1) }
                case 7, 8, 16, 19, 20: width = 2
                case 15: width = 3
                case 3, 4, 9...12, 17, 18: width = 4
                case 5, 6: width = 8; slot += 1
                default: throw invalid
                }
                output.append(try take(width))
            }
            guard output.count <= size else { throw invalid }
        }
        guard slot == count, input.count - cursor == size - output.count else { throw invalid }
        output.append(input[cursor...])
        return output
    }

    /// JIMAGE tables use the image byte order, location attributes use big endian.
    func javaImage() throws -> ArtifactInspection {
        let header = try read(0, 28)
        let little = header.starts(with: [0xda, 0xda, 0xfe, 0xca])
        func word(_ data: Data, _ offset: Int) -> Int {
            let bytes = data[offset..<(offset + 4)]
            if little { return bytes.reversed().reduce(0) { $0 << 8 | Int($1) } }
            return bytes.reduce(0) { $0 << 8 | Int($1) }
        }
        // Version 1.1 (JDK 27) adds a preview flags attribute to each location.
        let version = word(header, 4)
        guard word(header, 0) == 0xcafedada, version == 0x10000 || version == 0x10001 else { throw invalid }
        let lastKind = version == 0x10001 ? 8 : 7
        let count = word(header, 12), slots = word(header, 16)
        let locations = word(header, 20), strings = word(header, 24)
        let indexSize = 28 + slots * 8 + locations + strings
        guard count <= slots, slots <= 1_000_000, indexSize <= 64 * 1024 * 1024,
              locations > 0, strings > 0 else { throw invalid }
        let index = try read(0, indexSize)
        let start = 28 + slots * 8, pool = start + locations
        func string(_ offset: UInt64) throws -> String {
            if offset == 0 { return "" }
            guard offset < strings else { throw invalid }
            let begin = pool + Int(offset)
            guard let end = index[begin..<min(begin + 4097, indexSize)].firstIndex(of: 0),
                  let value = String(data: index[begin..<end], encoding: .utf8) else { throw invalid }
            return value
        }
        // Compressed resource headers follow image byte order, unlike location attributes.
        func unzipModule(_ input: Data, expected: UInt64, budget: inout Int) throws -> Data {
            guard expected > 0, expected <= 1_048_576 else { throw invalid }
            var data = input
            for _ in 0..<4 {
                guard data.count > 29, word(data, 0) == 0xcafefafa else { throw invalid }
                func length(_ offset: Int) throws -> Int {
                    let high = word(data, offset + (little ? 4 : 0))
                    guard high == 0 else { throw invalid }
                    return word(data, offset + (little ? 0 : 4))
                }
                let packed = try length(4), unpacked = try length(12)
                let terminal = data[28]
                guard packed == data.count - 29, unpacked > 0, unpacked <= min(budget, 1_048_576),
                      terminal <= 1, terminal == 0 || unpacked == expected else { throw invalid }
                budget -= unpacked
                switch try string(UInt64(word(data, 20))) {
                case "zip":
                    data = try ArtifactZlib.decode(data.dropFirst(29), size: unpacked)
                case "compact-cp" where terminal == 1:
                    data = try expandPool(Data(data.dropFirst(29)), size: unpacked) { offset in
                        guard offset < strings else { throw invalid }
                        let start = pool + offset
                        guard let end = index[start..<min(indexSize, start + 65536)].firstIndex(of: 0) else { throw invalid }
                        return index[start..<end]
                    }
                default: throw invalid
                }
                if terminal == 1 { return data }
            }
            throw invalid
        }
        var rows = [String]()
        var seen = Set<Int>()
        var compressed = 0
        var moduleRows = [String](), skippedModules = 0
        var moduleBudget = 2 * 1024 * 1024, attempts = 0
        var output = 0
        for slot in 0..<slots {
            if slot % 256 == 0 { try Task.checkCancellation() }
            let location = word(index, 28 + slots * 4 + slot * 4)
            if location == 0 { continue }
            guard location < locations, seen.insert(location).inserted else { throw invalid }
            var cursor = start + location
            var attributes = [UInt64](repeating: 0, count: 9)
            var mask = 0
            while true {
                guard cursor < pool else { throw invalid }
                let tag = Int(index[cursor])
                cursor += 1
                if tag == 0 { break }
                let kind = tag >> 3, width = (tag & 7) + 1
                guard (1...lastKind).contains(kind), mask & (1 << kind) == 0, width <= pool - cursor else { throw invalid }
                mask |= 1 << kind
                attributes[kind] = index[cursor..<(cursor + width)].reduce(0) { $0 << 8 | UInt64($1) }
                cursor += width
            }
            let stored = attributes[6] == 0 ? attributes[7] : attributes[6]
            let remaining = size - UInt64(indexSize)
            guard attributes[3] > 0, attributes[5] <= remaining, stored <= remaining - attributes[5] else { throw invalid }
            if attributes[6] != 0 { compressed += 1 }
            // Descriptors can occur after the displayed resource prefix in a large JDK.
            if attributes[2] == 0, attributes[3] < strings,
               index[(pool + Int(attributes[3]))...].starts(with: "module-info\0".utf8),
               try string(attributes[4]) == "class" {
                attempts += 1
                do {
                    guard attempts <= 256 else { throw invalid }
                    let owner = try string(attributes[1])
                    guard stored > 0, stored <= min(moduleBudget, 1_048_576),
                          !owner.isEmpty else { throw invalid }
                    moduleBudget -= Int(stored)
                    var data = try read(UInt64(indexSize) + attributes[5], Int(stored))
                    if attributes[6] != 0 {
                        data = try unzipModule(data, expected: attributes[7], budget: &moduleBudget)
                    }
                    var reader = JVMClass(data)
                    let details = try reader.moduleRows(expectedModule: owner)
                    let header = "slot=\(slot) path=" + (owner + "/module-info.class").debugDescription
                    let cost = details.reduce(header.utf8.count) { $0 + $1.utf8.count }
                    guard cost <= moduleBudget, moduleRows.count + details.count < 5000 else { throw invalid }
                    moduleBudget -= cost
                    moduleRows.append(header)
                    moduleRows += details
                } catch {
                    try Task.checkCancellation()
                    skippedModules += 1
                }
            }
            guard rows.count < 5000, output < 2 * 1024 * 1024 else { continue }
            let module = try string(attributes[1]), parent = try string(attributes[2])
            let base = try string(attributes[3]), ext = try string(attributes[4])
            let path = [module, parent, base].filter { !$0.isEmpty }.joined(separator: "/") + (ext.isEmpty ? "" : "." + ext)
            let row = "slot=\(slot) path=\(path.debugDescription) offset=\(UInt64(indexSize) + attributes[5]) stored=\(stored) unpacked=\(attributes[7])"
            rows.append(row)
            output += row.utf8.count
        }
        guard seen.count == count else { throw invalid }
        let scope = moduleRows.isEmpty ? "location index only" : "location index and base module descriptors"
        var facts = ["resources = \(count)", "compressed = \(compressed)", "indexBytes = \(indexSize)",
                     "byteOrder = \(little ? "little" : "big")", "scope = " + scope]
        if skippedModules > 0 { facts.append("skippedModules = \(skippedModules)") }
        var groups = [ArtifactInspection.Group(key: "header", rows: facts), .init(key: "resources", rows: rows)]
        if !moduleRows.isEmpty { groups.append(.init(key: "javaModules", rows: moduleRows)) }
        return ArtifactInspection(format: "Java JIMAGE", groups: groups, incomplete: rows.count != count || skippedModules > 0)
    }
}

extension OfflineImage {
    /// Read definite-length DER envelopes. Optional manifest and restore data remain opaque.
    func image4(_ source: URL) throws -> ArtifactInspection {
        var cursor: UInt64 = 0
        func element(_ expected: UInt8, until end: UInt64) throws -> Range<UInt64> {
            guard cursor <= end, end - cursor >= 2 else { throw invalid }
            let prefix = try read(cursor, 2)
            guard prefix[0] == expected else { throw invalid }
            cursor += 2
            var length = UInt64(prefix[1])
            if length >= 128 {
                let width = Int(length - 128)
                guard (1...8).contains(width), UInt64(width) <= end - cursor else { throw invalid }
                let bytes = try read(cursor, width)
                guard bytes[0] != 0 else { throw invalid }
                cursor += UInt64(width)
                length = bytes.reduce(0) { $0 << 8 | UInt64($1) }
                guard length >= 128 else { throw invalid }
            }
            guard length <= end - cursor else { throw invalid }
            let start = cursor
            cursor += length
            return start..<cursor
        }
        func string(until end: UInt64) throws -> String {
            let range = try element(22, until: end)
            guard range.upperBound - range.lowerBound <= 4096,
                  let text = String(data: try read(range.lowerBound, Int(range.upperBound - range.lowerBound)),
                                    encoding: .ascii) else { throw invalid }
            return text
        }
        let root = try element(48, until: size)
        cursor = root.lowerBound
        let magic = try string(until: root.upperBound)
        guard magic == "IMG4" || magic == "IM4P" else { throw invalid }
        var end = root.upperBound
        var facts = ["container = \(magic)", "bytes = \(size)", "scope = payload envelope only"]
        if magic == "IMG4" {
            let child = try element(48, until: end)
            facts.append("optionalContainerBytes = \(end - cursor)")
            cursor = child.lowerBound
            end = child.upperBound
            guard try string(until: end) == "IM4P" else { throw invalid }
        }
        let kind = try string(until: end)
        guard kind.utf8.count == 4 else { throw invalid }
        let description = try string(until: end)
        let payload = try element(4, until: end)
        let length = payload.upperBound - payload.lowerBound
        facts += ["type = \(kind.debugDescription)", "description = \(description.debugDescription)",
                  "optionalPayloadBytes = \(end - cursor)", "payloadBytes = \(length)"]
        return try GPUAssetInspection.regionReport(format: "Apple Image4", source: source, facts: facts,
            regions: ["payload.bin offset=\(payload.lowerBound) bytes=\(length)"], ranges: [payload],
            incomplete: root.upperBound != size, read: read)
    }

    func amiga(_ source: URL) throws -> ArtifactInspection {
        var cursor: UInt64 = 0
        func word() throws -> UInt64 {
            let bytes = try read(cursor, 4)
            cursor += 4
            return bytes.reduce(0) { $0 << 8 | UInt64($1) }
        }
        func skip(_ words: UInt64) throws {
            guard words <= (size - cursor) / 4 else { throw invalid }
            cursor += words * 4
        }
        guard try word() == 1011 else { throw invalid }
        var libraries = 0
        while true {
            let length = try word()
            if length == 0 { break }
            guard libraries < 256 else { throw invalid }
            try skip(length)
            libraries += 1
        }
        let slots = try word(), first = try word(), last = try word()
        guard first <= last, last < slots, last - first < 4096 else { throw invalid }
        var allocations = [UInt64]()
        for _ in first...last {
            let entry = try word()
            if entry >> 30 == 3 { _ = try word() }
            allocations.append((entry & 0x3fff_ffff) * 4)
        }
        var facts = ["first = \(first)", "last = \(last)", "residentLibraries = \(libraries)"]
        var ranges = [Range<UInt64>]()
        var regions = [String]()
        var index = 0
        var active = false
        var budget = 50000
        var unsupported: UInt64?
        scan: while cursor < size && index < allocations.count && budget > 0 {
            try Task.checkCancellation()
            budget -= 1
            let tag = try word() & 0x3fff_ffff
            switch tag {
            case 1001, 1002, 1003:
                guard !active else { throw invalid }
                let length = try word() * 4
                guard length <= allocations[index] else { throw invalid }
                let name = tag == 1001 ? "code" : (tag == 1002 ? "data" : "bss")
                let id = first + UInt64(index)
                facts.append("hunk=\(id) kind=\(name) bytes=\(length) allocated=\(allocations[index])")
                if tag != 1003 && length > 0 {
                    let start = cursor
                    try skip(length / 4)
                    ranges.append(start..<cursor)
                    regions.append("\(name)-\(id).bin offset=\(start) bytes=\(length)")
                }
                active = true
            case 1000, 1009:
                try skip(word())
            case 1004, 1005, 1006, 1008:
                while true {
                    guard budget > 0 else { throw invalid }
                    budget -= 1
                    let count = try word()
                    if count == 0 { break }
                    try skip(count + 1)
                }
            case 1010:
                guard active else { throw invalid }
                active = false
                index += 1
            default:
                unsupported = tag
                break scan
            }
        }
        if let unsupported { facts.append("unsupportedHunk = \(unsupported)") }
        guard index == allocations.count || unsupported != nil || budget == 0 else { throw invalid }
        return try GPUAssetInspection.regionReport(format: "Amiga Hunk", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: index != allocations.count || cursor != size, read: read)
    }
}

extension OfflineImage {
    func switchImage(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 128)
        func word(_ at: Int) -> UInt64 {
            header[at..<(at + 4)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        let nso = header.starts(with: "NSO0".utf8)
        guard nso || header[16..<20].elementsEqual("NRO0".utf8) else { throw invalid }
        let minimum: UInt64 = nso ? 256 : 128
        let extent = nso ? size : word(24)
        guard extent >= minimum, extent <= size else { throw invalid }
        let flags = word(nso ? 12 : 28)
        let unknown = flags & ~(nso ? UInt64(0xbf) : 3)
        var partial = unknown != 0 || (!nso && flags & 2 != 0)
        var budget: UInt64 = 64 * 1024 * 1024
        let buildID = header[64..<96].map { String(format: "%02x", $0) }.joined()
        var facts = ["bytes = \(size)", "imageBytes = \(extent)", "flags = \(flags)",
                     "buildID = \(buildID)", "bssBytes = \(word(nso ? 60 : 56))",
                     "version = \(word(nso ? 4 : 20))", "unknownFlags = \(unknown)",
                     "scope = stored ranges and segment metadata"]
        if !nso {
            let mod = word(4)
            facts.append("mod0Offset = \(mod)")
            if mod <= size - 4 {
                let present = try read(mod, 4).elementsEqual("MOD0".utf8)
                facts.append("mod0Present = \(present)")
            }
        }
        var regions = [String]()
        var ranges = [Range<UInt64>]()
        for (index, name) in ["text", "rodata", "data"].enumerated() {
            let field = nso ? 16 + index * 16 : 32 + index * 8
            let start = word(field)
            let address = nso ? word(field + 4) : start
            let memory = word(field + (nso ? 8 : 4))
            let compressed = nso && flags & (1 << index) != 0
            let stored = compressed ? word(96 + index * 4) : memory
            guard start <= extent, stored <= extent - start, !compressed || stored > 0 else { throw invalid }
            facts.append("\(name) address=\(address) memoryBytes=\(memory) compressed=\(compressed)")
            if stored == 0 { continue }
            let range = start..<(start + stored)
            guard (start >= minimum || (!nso && index == 0 && start == 0)),
                  !ranges.contains(where: { $0.overlaps(range) }) else { throw invalid }
            ranges.append(range)
            regions.append("\(name).bin offset=\(start) bytes=\(stored)")
            guard nso else { continue }
            try Task.checkCancellation()
            let check = flags & (8 << index) != 0
            let zbic = compressed && flags & 128 != 0
            let codec = compressed ? (zbic ? "zbic" : "lz4") : "none"
            facts.append("\(name).compression = \(codec)")
            guard !zbic, stored + memory <= budget else {
                partial = true
                facts.append("\(name).loaded = skipped")
                continue
            }
            budget -= stored + memory
            let input = try read(start, Int(stored))
            let loaded: Data
            if compressed {
                // One spare byte distinguishes exact output from a filled, truncated destination.
                var output = [UInt8](repeating: 0, count: Int(memory) + 1)
                let capacity = output.count
                let written = input.withUnsafeBytes { bytes in
                    compression_decode_buffer(&output, capacity, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                              input.count, nil, COMPRESSION_LZ4_RAW)
                }
                guard written > 0, written == memory else {
                    facts.append("\(name).loaded = invalid")
                    partial = true
                    continue
                }
                loaded = Data(output.prefix(written))
            } else {
                loaded = input
            }
            if index == 0, loaded.count >= 8 {
                let mod = loaded[4..<8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                facts.append("mod0Offset = \(mod)")
            }
            if check || compressed {
                let digest = SHA256.hash(data: loaded)
                facts.append("\(name).loadedSHA256 = " + digest.map { String(format: "%02x", $0) }.joined())
                if check {
                    let matches = try read(UInt64(160 + index * 32), 32).elementsEqual(digest)
                    facts.append("\(name).hashMatches = \(matches)")
                    if !matches { partial = true }
                }
            }
        }
        guard !ranges.isEmpty else { throw invalid }
        if extent < size { facts.append("trailingBytes = \(size - extent)") }
        if !nso, size - extent >= 4, try read(extent, 4).elementsEqual("ASET".utf8) {
            let assets = try read(extent, 56)
            func value(_ at: Int, _ width: Int = 8) -> UInt64 {
                assets[at..<(at + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
            }
            facts += ["assetOffset = \(extent)", "assetVersion = \(value(4, 4))"]
            for (index, name) in ["icon.jpg", "control.nacp", "romfs.bin"].enumerated() {
                let relative = value(8 + 16 * index), length = value(16 + 16 * index)
                if length == 0 { continue }
                guard relative >= 56, relative <= size - extent, length <= size - extent - relative else { throw invalid }
                let start = extent + relative
                let range = start..<(start + length)
                guard !ranges.contains(where: { $0.overlaps(range) }) else { throw invalid }
                ranges.append(range)
                regions.append("\(name) offset=\(start) bytes=\(length)")
            }
        }
        return try GPUAssetInspection.regionReport(format: nso ? "Switch NSO" : "Switch NRO", source: source,
            facts: facts, regions: regions, ranges: ranges, incomplete: partial, read: read)
    }

    /// The table layout changes between Unity revisions. Only name the common prefix.
    func il2cpp(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 16)
        func word(_ bytes: Data, _ at: Int) -> UInt64 {
            bytes[at..<(at + 4)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        let version = word(header, 4), end = word(header, 8)
        guard word(header, 0) == 0xfab11baf, (24...31).contains(version),
              (32...4096).contains(end), end % 8 == 0 else { throw invalid }
        let table = try read(0, Int(end))
        let names = ["stringLiterals", "stringLiteralData", "strings", "events", "properties", "methods"]
        var ranges = [Range<UInt64>]()
        var regions = [String]()
        for index in 0..<(Int(end) / 8 - 1) {
            let offset = word(table, 8 + index * 8), length = word(table, 12 + index * 8)
            if length == 0 { continue }
            guard offset >= end, offset <= size, length <= size - offset else { throw invalid }
            let range = offset..<(offset + length)
            guard !ranges.contains(where: { $0.overlaps(range) }) else { throw invalid }
            let name = index < names.count ? names[index] : "table-\(index)"
            ranges.append(range)
            regions.append("\(name).bin offset=\(offset) bytes=\(length)")
        }
        let facts = ["version = \(version)", "headerBytes = \(end)", "tables = \(end / 8 - 1)",
                     "nonemptyTables = \(ranges.count)", "scope = metadata table ranges only"]
        return try GPUAssetInspection.regionReport(format: "Unity IL2CPP", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: false, read: read)
    }
}

extension OfflineImage {
    /// End offset of a named little-endian ELF section, or nil when the file is not such an ELF or lacks it.
    private func elfSectionEnd(_ wanted: String) throws -> UInt64? {
        guard size >= 64 else { return nil }
        let header = try read(0, 64)
        guard header.starts(with: [0x7f, 0x45, 0x4c, 0x46]), header[5] == 1, [1, 2].contains(header[4]) else { return nil }
        let wide = header[4] == 2
        func value(_ data: Data, _ at: Int, _ width: Int) -> UInt64 {
            data[at..<(at + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        let shoff = value(header, wide ? 40 : 32, wide ? 8 : 4)
        let entry = UInt64(wide ? 64 : 40), count = value(header, wide ? 60 : 48, 2), names = value(header, wide ? 62 : 50, 2)
        guard value(header, wide ? 58 : 46, 2) == entry, count > 0, count <= 4096, names < count,
              shoff <= size, count * entry <= size - shoff else { return nil }
        let table = try read(shoff, Int(count * entry))
        func field(_ index: Int, _ at: Int, _ narrowAt: Int) -> UInt64 {
            let base = index * Int(entry)
            return wide ? value(table, base + at, 8) : value(table, base + narrowAt, 4)
        }
        let namesOffset = field(Int(names), 24, 16), namesSize = field(Int(names), 32, 20)
        guard namesSize <= 1 << 20, namesOffset <= size, namesSize <= size - namesOffset else { return nil }
        let strings = try read(namesOffset, Int(namesSize))
        let target = Data(wanted.utf8) + [0]
        for index in 0..<Int(count) {
            let name = Int(value(table, index * Int(entry), 4))
            guard name + target.count <= strings.count, strings[name..<(name + target.count)] == target else { continue }
            let offset = field(index, 24, 16), bytes = field(index, 32, 20)
            guard offset <= size, bytes <= size - offset else { return nil }
            return offset + bytes
        }
        return nil
    }

    /// Modern PyInstaller CArchive cookie at EOF or at the end of the ELF "pydata" section. Entries stay in their stored form.
    func pythonArchive(_ source: URL) throws -> ArtifactInspection? {
        guard size >= 88 else { return nil }
        let magic: [UInt8] = [77, 69, 73, 12, 11, 10, 11, 14]
        var archiveEnd = size
        var cookie = try read(size - 88, 88)
        // PyInstaller 4+ on Linux keeps the archive in the ELF section "pydata", before the section headers.
        if !cookie.starts(with: magic), let end = try elfSectionEnd("pydata"), end >= 88 {
            archiveEnd = end
            cookie = try read(end - 88, 88)
        }
        guard cookie.starts(with: magic) else { return nil }
        func word(_ data: Data, _ at: Int) -> UInt64 {
            data[at..<(at + 4)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        let length = word(cookie, 8), offset = word(cookie, 12), bytes = word(cookie, 16)
        guard length >= 88, length <= archiveEnd, bytes <= 16 * 1024 * 1024,
              offset + bytes <= length - 88 else { throw invalid }
        let base = archiveEnd - length
        let toc = try read(base + offset, Int(bytes))
        let version = word(cookie, 20)
        let library = String(decoding: cookie[24...].prefix { $0 != 0 }, as: UTF8.self)
        var facts = ["archiveOffset = \(base)", "archiveBytes = \(length)", "pythonVersionCode = \(version)",
                     "pythonLibrary = \(library.debugDescription)", "scope = stored CArchive entries"]
        var cursor = 0
        var members = [String]()
        var regions = [String]()
        var ranges = [Range<UInt64>]()
        var nameBudget = 1024 * 1024
        while cursor < toc.count && members.count < 5000 {
            try Task.checkCancellation()
            guard toc.count - cursor >= 19 else { throw invalid }
            let entry = Int(word(toc, cursor))
            guard entry >= 19, entry <= toc.count - cursor else { throw invalid }
            let start = word(toc, cursor + 4), stored = word(toc, cursor + 8), decoded = word(toc, cursor + 12)
            let flag = toc[cursor + 16], kind = toc[cursor + 17]
            guard start + stored <= offset, flag <= 1, flag == 1 || stored == decoded,
                  (32...126).contains(kind) else { throw invalid }
            let field = toc[(cursor + 18)..<(cursor + entry)]
            guard let end = field.firstIndex(of: 0), end - field.startIndex <= min(8192, nameBudget),
                  let name = String(data: field[..<end], encoding: .utf8) else { throw invalid }
            nameBudget -= end - field.startIndex
            let index = members.count
            let label = "entry-\(index).bin offset=\(base + start) bytes=\(stored)"
            members.append("\(label) type=\(UnicodeScalar(kind)) compressed=\(flag == 1) decodedBytes=\(decoded) name=\(name.debugDescription)")
            if stored > 0 {
                ranges.append((base + start)..<(base + start + stored))
                regions.append(label)
            }
            cursor += entry
        }
        facts.append("entriesRead = \(members.count)")
        let report = try GPUAssetInspection.regionReport(format: "PyInstaller CArchive", source: source,
            facts: facts, regions: regions, ranges: ranges, incomplete: cursor != toc.count, read: read)
        return ArtifactInspection(format: report.format, groups: report.groups + [.init(key: "members", rows: members)],
                                  incomplete: report.incomplete, assetRegions: report.assetRegions)
    }
}

extension OfflineImage {
    func labView(_ source: URL) throws -> ArtifactInspection {
        func number(_ bytes: Data, _ offset: Int, _ width: Int = 4) -> Int {
            bytes[offset..<(offset + width)].reduce(0) { $0 << 8 | Int($1) }
        }
        func label(_ bytes: Data, _ offset: Int, _ length: Int = 4) -> String {
            String(data: bytes[offset..<(offset + length)], encoding: .isoLatin1) ?? ""
        }
        let header = try read(0, 32)
        guard header.starts(with: "RSRC".utf8) else { throw invalid }
        let infoStart = number(header, 16), infoLength = number(header, 20)
        let dataStart = number(header, 24), dataLength = number(header, 28)
        guard infoStart >= 32, (56...16_777_216).contains(infoLength), dataStart >= 32,
              dataStart + dataLength <= size,
              !(infoStart..<(infoStart + infoLength)).overlaps(dataStart..<(dataStart + dataLength)) else { throw invalid }
        let info = try read(UInt64(infoStart), infoLength)
        let table = number(info, 44), limit = min(infoLength, number(info, 48))
        guard table >= 52, table <= limit - 4 else { throw invalid }
        let count = number(info, table) + 1
        let first = table + 4, end = first + count * 12
        guard count <= 4096, end <= limit else { throw invalid }
        var blocks = [(name: String, start: Int, count: Int)]()
        var names = end
        var total = 0
        for position in stride(from: first, to: end, by: 12) {
            let sections = number(info, position + 4) + 1
            let start = table + number(info, position + 8)
            total += sections
            guard total <= 4096, start >= end, start + sections * 20 <= limit else { throw invalid }
            names = max(names, start + sections * 20)
            blocks.append((label(info, position), start, sections))
        }
        var facts = ["formatVersion = \(number(header, 6, 2))", "fileType = \(label(header, 8).debugDescription)",
                     "creator = \(label(header, 12).debugDescription)", "blocks = \(count)", "sections = \(total)",
                     "dataOffset = \(dataStart)", "dataBytes = \(dataLength)", "infoOffset = \(infoStart)",
                     "infoBytes = \(infoLength)", "scope = stored sections"]
        var regions = [String]()
        var ranges = [Range<UInt64>]()
        var entries = [String]()
        for block in blocks {
            try Task.checkCancellation()
            for index in 0..<block.count {
                let at = block.start + index * 20
                let identifier = Int32(bitPattern: UInt32(number(info, at)))
                let nameOffset = number(info, at + 4)
                let offset = number(info, at + 12)
                guard offset <= dataLength - 4 else { throw invalid }
                let location = UInt64(dataStart + offset)
                let length = number(try read(location, 4), 0)
                guard length <= dataLength - offset - 4 else { throw invalid }
                var row = "block=\(block.name.debugDescription) index=\(identifier) offset=\(location + 4) bytes=\(length)"
                if nameOffset != 0xffff_ffff {
                    let pos = names + nameOffset
                    guard pos < infoLength else { throw invalid }
                    let width = Int(info[pos])
                    guard width <= infoLength - pos - 1 else { throw invalid }
                    row += " name=\(label(info, pos + 1, width).debugDescription)"
                }
                if length > 0 {
                    regions.append("section-\(entries.count).bin offset=\(location + 4) bytes=\(length)")
                    ranges.append((location + 4)..<(location + 4 + UInt64(length)))
                }
                if block.name == "vers", length >= 4 {
                    let version = try read(location + 4, 4)
                    let tens = version[0] >> 4, units = version[0] & 15, minor = version[1] >> 4
                    if tens <= 9, units <= 9, minor <= 9 { facts.append("version = \(tens * 10 + units).\(minor)") }
                }
                entries.append(row)
            }
        }
        let report = try GPUAssetInspection.regionReport(format: "LabVIEW RSRC", source: source, facts: facts,
            regions: regions, ranges: ranges, incomplete: false, read: read)
        return ArtifactInspection(format: report.format, groups: report.groups + [.init(key: "sections", rows: entries)],
                                  incomplete: report.incomplete, assetRegions: report.assetRegions)
    }
}

extension OfflineImage {
    func metaTrader(_ source: URL) throws -> ArtifactInspection {
        let header = try read(0, 744)
        let ex4 = header.starts(with: "EX-".utf8)
        guard ex4 || header.starts(with: "EX5".utf8) else { throw invalid }
        func word(_ bytes: Data, _ at: Int, _ width: Int = 4) -> UInt64 {
            bytes[at..<(at + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        func string(_ bytes: Data, _ at: Int, _ width: Int) -> String {
            var end = at
            while end < at + width && word(bytes, end, 2) != 0 { end += 2 }
            return String(data: bytes[at..<end], encoding: .utf16LittleEndian) ?? "<invalid UTF-16>"
        }
        let count = word(header, 20), table = word(header, 24), section = word(header, 28)
        let bodyEnd = count == 0 ? size : table
        guard count <= 4096, bodyEnd >= 744, bodyEnd <= size, count * 156 <= size - bodyEnd else { throw invalid }
        let kind: String = switch header[3] {
        case 1: "script"
        case 2: "expert"
        case 3 where ex4: "library"
        case 4: "indicator"
        default: "unknown"
        }
        let facts = ["programType = \(kind)", "typeCode = \(header[3])", "build = \(word(header, 6, 2))",
                     "resources = \(count)", "resourceOffset = \(table)", "resourceBytes = \(section)",
                     "copyright = \(string(header, 168, 256).debugDescription)",
                     "link = \(string(header, 424, 256).debugDescription)",
                     "version = \(string(header, 680, 64).debugDescription)", "scope = stored bytes only"]
        var partial = count == 0 ? table != 0 || section != 0 : section != size - table
        var regions = [String]()
        var ranges = [Range<UInt64>]()
        if bodyEnd > 744 {
            ranges.append(744..<bodyEnd)
            regions.append("body.bin offset=744 bytes=\(bodyEnd - 744)")
        }
        let entries = try read(bodyEnd, Int(count * 156))
        let base = bodyEnd + count * 156
        var members = [String]()
        for index in 0..<Int(count) {
            try Task.checkCancellation()
            let at = index * 156
            // Real EX4/EX5 files leave the packed size at zero when the resource is stored as is.
            let unpacked = word(entries, at + 4), packed = word(entries, at + 8)
            let offset = word(entries, at), stored = packed == 0 ? unpacked : packed
            let name = string(entries, at + 28, 128)
            let row = "resource=\(index) type=\(word(entries, at + 12)) index=\(word(entries, at + 16)) name=\(name.debugDescription) unpacked=\(unpacked)"
            guard offset <= size - base, stored <= size - base - offset else {
                members.append(row + " invalidRange")
                partial = true
                continue
            }
            let start = base + offset
            members.append(row + " offset=\(start) bytes=\(stored)")
            if stored > 0 {
                ranges.append(start..<(start + stored))
                regions.append("resource-\(index).bin offset=\(start) bytes=\(stored)")
            }
        }
        let report = try GPUAssetInspection.regionReport(format: ex4 ? "MetaTrader EX4" : "MetaTrader EX5",
            source: source, facts: facts, regions: regions, ranges: ranges, incomplete: partial, read: read)
        return ArtifactInspection(format: report.format, groups: report.groups + [.init(key: "resources", rows: members)],
                                  incomplete: report.incomplete, assetRegions: report.assetRegions)
    }
}
