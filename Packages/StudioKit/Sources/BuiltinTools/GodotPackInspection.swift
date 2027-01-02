import CryptoKit
import Foundation

/// Standalone, PE/ELF section and footer-delimited PCK files. Resource paths are labels, never filesystem destinations.
enum GodotPackInspection {
    static func inspect(_ file: FileHandle, source: URL) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        var size = try file.seekToEnd()
        var cursor: UInt64 = 0
        try file.seek(toOffset: 0)
        func read(_ count: Int) throws -> Data {
            guard cursor <= size, UInt64(count) <= size - cursor else { throw invalid }
            if count == 0 { return Data() }
            guard let data = try file.read(upToCount: count), data.count == count else { throw invalid }
            cursor += UInt64(count)
            return data
        }
        func number(_ width: Int = 4) throws -> UInt64 {
            try read(width).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        let magic = Data("GDPC".utf8)
        func seek(_ position: UInt64) throws {
            guard position <= size else { throw invalid }
            try file.seek(toOffset: position)
            cursor = position
        }
        func sectionPack(start: UInt64, length: UInt64) throws -> Range<UInt64> {
            guard start <= size, length <= size - start, length >= 4 else { throw invalid }
            try seek(start)
            let prefix = try read(Int(min(length, 11)))
            guard let match = prefix.range(of: magic) else { throw invalid }
            return (start + UInt64(match.lowerBound))..<(start + length)
        }
        func elfPack() throws -> Range<UInt64> {
            try seek(4)
            guard try read(3) == Data([2, 1, 1]) else { throw invalid }
            try seek(40)
            let table = try number(8)
            try seek(58)
            let stride = try number(2), count = try number(2), strings = try number(2)
            guard stride == 64, table >= 64, table <= size, count <= (size - table) / stride,
                  strings > 0, strings < count else { throw invalid }
            try seek(table + strings * stride + 4)
            guard try number() == 3 else { throw invalid }
            try seek(table + strings * stride + 24)
            let names = try number(8), length = try number(8)
            guard names <= size, length <= size - names else { throw invalid }
            for index in 1..<count {
                try Task.checkCancellation()
                let entry = table + index * stride
                try seek(entry)
                let name = try number()
                guard name < length, length - name >= 4, try number() == 1 else { continue }
                try seek(names + name)
                guard try read(4) == Data([112, 99, 107, 0]) else { continue }
                try seek(entry + 24)
                let start = try number(8), bytes = try number(8)
                guard start >= 64, start <= size, bytes <= size - start,
                      start >= table + count * stride || start + bytes <= table else { throw invalid }
                return try sectionPack(start: start, length: bytes)
            }
            throw invalid
        }
        func pePack() throws -> Range<UInt64> {
            try seek(60)
            let pe = try number()
            guard pe >= 64 else { throw invalid }
            try seek(pe)
            guard try read(4) == Data([80, 69, 0, 0]) else { throw invalid }
            try seek(pe + 6)
            let sections = try number(2)
            try seek(pe + 20)
            let table = pe + 24 + (try number(2))
            let tableEnd = table + sections * 40
            guard (1...96).contains(sections), tableEnd <= size else { throw invalid }
            for index in 0..<sections {
                let entry = table + index * 40
                try seek(entry)
                guard try read(8) == Data([112, 99, 107, 0, 0, 0, 0, 0]) else { continue }
                try seek(entry + 16)
                let length = try number(), start = try number()
                guard start >= tableEnd else { throw invalid }
                return try sectionPack(start: start, length: length)
            }
            throw invalid
        }
        var origin: UInt64 = 0
        let header = try read(4)
        if header != magic {
            guard size >= 12 else { throw invalid }
            try seek(size - 12)
            let length = try number(8)
            if try read(4) == magic {
                guard length <= size - 12 else { throw invalid }
                size -= 12
                origin = size - length
            } else {
                let section: Range<UInt64>
                if header.starts(with: "MZ".utf8) {
                    section = try pePack()
                } else if header == Data([127, 69, 76, 70]) {
                    section = try elfPack()
                } else {
                    throw invalid
                }
                origin = section.lowerBound
                size = section.upperBound
            }
            try seek(origin)
            guard try read(4) == magic else { throw invalid }
        }
        let version = try number()
        guard (1...4).contains(version) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let engine = try [number(), number(), number()].map { String($0) }.joined(separator: ".")
        let flags: UInt64 = version >= 2 ? try number() : 0
        var base: UInt64 = version >= 2 ? try number(8) : 0
        if version >= 3 || flags & 2 != 0 {
            guard base <= UInt64.max - origin else { throw invalid }
            base += origin
        }
        if version >= 3 {
            let relative = try number(8)
            guard relative >= cursor - origin, relative <= size - origin else { throw invalid }
            let offset = origin + relative
            try seek(offset)
        } else {
            _ = try read(64)
        }
        let directory = cursor
        let count = try number()
        var facts = ["version = \(version)", "engine = \(engine)", "flags = \(flags)", "fileBase = \(base)",
                     "directoryOffset = \(directory)", "entries = \(count)"]
        if origin > 0 { facts.append("packOffset = \(origin)") }
        if flags & 1 != 0 {
            facts.append("encryptedDirectory")
            return ArtifactInspection(format: "Godot PCK", groups: [.init(key: "header", rows: facts)], incomplete: true)
        }
        guard count <= 100_000 else { throw CocoaError(.fileReadTooLarge) }
        var members = [(name: String, offset: UInt64, length: UInt64, flags: UInt64, md5: String)]()
        for _ in 0..<count {
            try Task.checkCancellation()
            let length = try number()
            guard (1...4096).contains(length), cursor - directory <= 16 * 1024 * 1024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            let raw = try read(Int(length))
            let path = raw.prefix { $0 != 0 }
            guard !path.isEmpty, raw.dropFirst(path.count).allSatisfy({ $0 == 0 }),
                  let name = String(data: path, encoding: .utf8) else { throw invalid }
            let offset = try number(8), bytes = try number(8)
            let md5 = try read(16).map { String(format: "%02x", $0) }.joined()
            let attributes: UInt64 = version >= 2 ? try number() : 0
            members.append((name, offset, bytes, attributes, md5))
        }
        let directoryEnd = cursor
        var rows = [String](), regions = [GPUAssetRegion]()
        var partial = flags & ~UInt64(7) != 0 || count > 5000
        var budget: UInt64 = 64 * 1024 * 1024
        for (index, member) in members.enumerated() {
            try Task.checkCancellation()
            let label = "\(member.name.debugDescription) relativeOffset=\(member.offset) bytes=\(member.length) flags=\(member.flags) declaredMD5=\(member.md5)"
            if flags & 4 != 0 || member.flags != 0 {
                if index < 5000 { rows.append(label + (flags & 4 != 0 ? " external" : " flagged")) }
                partial = true
                continue
            }
            guard base <= size, member.offset <= size - base else { throw invalid }
            let start = base + member.offset
            guard member.length <= size - start else { throw invalid }
            if member.length > 0 {
                let minimum: UInt64 = version >= 3 ? origin + 40 : directoryEnd
                guard start >= minimum, start >= directoryEnd || start + member.length <= directory else { throw invalid }
            }
            guard index < 5000 else { continue }
            guard member.length <= budget else {
                rows.append(label + " sha256=skipped(byteLimit)")
                partial = true
                continue
            }
            budget -= member.length
            try seek(start)
            var remaining = member.length
            var hash = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                let bytes = min(remaining, 256 * 1024)
                hash.update(data: try read(Int(bytes)))
                remaining -= bytes
            }
            let digest = hash.finalize()
            rows.append(label + " sha256=" + digest.map { String(format: "%02x", $0) }.joined())
            regions.append(GPUAssetRegion(label: member.name.debugDescription, source: source, offset: start,
                                          count: Int(member.length), digest: digest))
        }
        return ArtifactInspection(format: "Godot PCK", groups: [
            .init(key: "header", rows: facts), .init(key: "members", rows: rows)
        ], incomplete: partial, assetRegions: regions)
    }
}
