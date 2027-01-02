import Foundation

/// Static headers and bounded cartridge checksums. No media decoding or ROM execution.
enum AssetHeaderInspection {
    static let extensions = ["png", "gif", "jpg", "jpeg", "wav", "flac", "gb", "gbc", "gba", "nds", "z64", "v64", "n64", "gen"]
    private static let limit = 1024 * 1024

    private static func checksum(_ file: FileHandle, range: Range<UInt64>, words: Bool) throws -> Int {
        try file.seek(toOffset: range.lowerBound)
        var remaining = range.upperBound - range.lowerBound
        var sum = 0, high = true
        while remaining > 0 {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: Int(min(remaining, 256 * 1024))), !part.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for byte in part {
                sum += words && high ? Int(byte) << 8 : Int(byte)
                high.toggle()
            }
            remaining -= UInt64(part.count)
        }
        return sum & 0xffff
    }

    static func inspect(_ file: FileHandle, source: URL, extension ext: String) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let count = ["jpg", "jpeg", "wav"].contains(ext) ? limit : 512
        guard let data = try file.read(upToCount: count), !data.isEmpty else { throw invalid }
        var bytes = Array(data)
        var rows = ["fileBytes = \(size)"]
        var partial = false
        let format: String
        func number(_ start: Int, _ length: Int, little: Bool = false) throws -> Int {
            guard start >= 0, start <= bytes.count - length else { throw invalid }
            let slice = bytes[start..<(start + length)]
            if little { return slice.reversed().reduce(0) { $0 << 8 | Int($1) } }
            return slice.reduce(0) { $0 << 8 | Int($1) }
        }
        func text(_ start: Int, _ length: Int) -> String {
            String(decoding: bytes.dropFirst(start).prefix(length).prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
        func dimensions(_ width: Int, _ height: Int) throws {
            guard width > 0, height > 0 else { throw invalid }
            rows += ["width = \(width)", "height = \(height)"]
        }
        switch ext {
        case "png":
            guard bytes.count >= 33, bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                  try number(8, 4) == 13, text(12, 4) == "IHDR" else { throw invalid }
            format = "PNG"
            try dimensions(number(16, 4), number(20, 4))
            rows += ["bitDepth = \(bytes[24])", "colorType = \(bytes[25])", "interlace = \(bytes[28])"]
        case "gif":
            guard bytes.count >= 13, ["GIF87a", "GIF89a"].contains(text(0, 6)) else { throw invalid }
            format = "GIF"
            try dimensions(number(6, 2, little: true), number(8, 2, little: true))
            let colors = bytes[10] & 128 == 0 ? 0 : 2 << Int(bytes[10] & 7)
            guard size >= UInt64(13 + 3 * colors) else { throw invalid }
            rows += ["version = \(text(3, 3))", "globalColors = \(colors)"]
        case "jpg", "jpeg":
            guard bytes.starts(with: [255, 216]) else { throw invalid }
            format = "JPEG"
            var offset = 2
            while true {
                guard offset < bytes.count, bytes[offset] == 255 else { throw invalid }
                while offset < bytes.count, bytes[offset] == 255 { offset += 1 }
                guard offset < bytes.count else { throw invalid }
                let marker = bytes[offset]
                offset += 1
                guard marker != 0xda, marker != 0xd9, marker != 0 else { throw invalid }
                if marker == 1 || (0xd0...0xd7).contains(marker) { continue }
                let length = try number(offset, 2)
                guard length >= 2, UInt64(offset + length) <= size else { throw invalid }
                if offset + length > bytes.count { partial = true; break }
                if (0xc0...0xcf).contains(marker), ![0xc4, 0xc8, 0xcc].contains(marker) {
                    guard length >= 11, length == 8 + Int(bytes[offset + 7]) * 3 else { throw invalid }
                    try dimensions(number(offset + 5, 2), number(offset + 3, 2))
                    rows += ["precision = \(bytes[offset + 2])", "components = \(bytes[offset + 7])",
                             "frameMarker = \(marker)"]
                    break
                }
                offset += length
            }
        case "flac":
            guard bytes.count >= 42, text(0, 4) == "fLaC", bytes[4] & 127 == 0,
                  try number(5, 3) == 34 else { throw invalid }
            format = "FLAC"
            let rate = try number(18, 3) >> 4
            guard rate > 0 else { throw invalid }
            let bits = try (number(20, 2) >> 4 & 31) + 1
            let samples = try number(21, 5) & 0xf_ffff_ffff
            rows += ["sampleRate = \(rate)", "channels = \((bytes[20] >> 1 & 7) + 1)",
                     "bitsPerSample = \(bits)", "totalSamples = \(samples)"]
        case "wav":
            guard text(0, 4) == "RIFF", text(8, 4) == "WAVE" else { throw invalid }
            format = "WAVE"
            let end = try number(4, 4, little: true) + 8
            guard end >= 12, UInt64(end) <= size else { throw invalid }
            var offset = 12, foundFormat = false, foundData = false
            while offset < end {
                guard end - offset >= 8 else { throw invalid }
                guard offset + 8 <= bytes.count else { partial = true; break }
                let kind = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
                let length = try number(offset + 4, 4, little: true)
                offset += 8
                let next = offset + length + length % 2
                guard next <= end else { throw invalid }
                if kind == "fmt ", !foundFormat {
                    guard length >= 16 else { throw invalid }
                    guard offset + 16 <= bytes.count else { partial = true; break }
                    let channels = try number(offset + 2, 2, little: true)
                    let rate = try number(offset + 4, 4, little: true)
                    guard channels > 0, rate > 0 else { throw invalid }
                    rows += ["encoding = \(try number(offset, 2, little: true))", "channels = \(channels)",
                             "sampleRate = \(rate)", "bitsPerSample = \(try number(offset + 14, 2, little: true))"]
                    foundFormat = true
                } else if kind == "data", !foundData {
                    rows += ["dataOffset = \(offset)", "dataBytes = \(length)"]
                    foundData = true
                }
                if foundFormat && foundData { break }
                offset = next
            }
            guard partial || (foundFormat && foundData) else { throw invalid }
        case "gb", "gbc":
            guard bytes.count >= 0x150, bytes[0x104..<0x108].elementsEqual([0xce, 0xed, 0x66, 0x66]) else { throw invalid }
            let color = [0x80, 0xc0].contains(bytes[0x143])
            format = color ? "Game Boy Color" : "Game Boy"
            let checksum = bytes[0x134...0x14c].reduce(UInt8(0)) { $0 &- $1 &- 1 }
            partial = checksum != bytes[0x14d]
            let maker = color && bytes[0x13f..<0x143].allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
            let titleLength = maker ? 11 : (color ? 15 : 16)
            if maker { rows.append("manufacturer = " + text(0x13f, 4)) }
            let rom = Int(bytes[0x148])
            let banks = rom <= 8 ? 2 << rom : [82: 72, 83: 80, 84: 96][rom]
            if let banks {
                rows += ["romBanks = \(banks)", "declaredROMBytes = \(banks * 16384)"]
                if size != UInt64(banks * 16384) { partial = true }
            } else { partial = true }
            let ram = [0, 2048, 8192, 32768, 131072, 65536]
            if Int(bytes[0x149]) < ram.count { rows.append("declaredRAMBytes = \(ram[Int(bytes[0x149])])") }
            else { partial = true }
            let declared = try number(0x14e, 2)
            rows += ["globalChecksum = \(declared)", "cgbFlag = \(bytes[0x143])",
                     "sgbSupported = \(bytes[0x146] == 3 && bytes[0x14b] == 0x33)"]
            if size <= 64 * 1024 * 1024 {
                let total = try self.checksum(file, range: 0..<size, words: false)
                let computed = (total - Int(bytes[0x14e]) - Int(bytes[0x14f])) & 0xffff
                rows += ["computedGlobalChecksum = \(computed)", "globalChecksumValid = \(computed == declared)"]
                if computed != declared { partial = true }
            } else {
                rows.append("globalChecksumSkipped = byteLimit")
                partial = true
            }
            rows += ["title = \(text(0x134, titleLength).debugDescription)",
                     "cartridgeType = \(bytes[0x147])", "romSizeCode = \(bytes[0x148])",
                     "ramSizeCode = \(bytes[0x149])", "headerChecksumValid = \(checksum == bytes[0x14d])"]
        case "gba":
            guard bytes.count >= 192, bytes[0xb2] == 0x96 else { throw invalid }
            format = "Game Boy Advance"
            func branch(_ offset: Int) throws -> Int? {
                guard offset + 4 <= bytes.count, bytes[offset + 3] == 0xea else { return nil }
                let immediate = try number(offset, 3, little: true)
                let signed = immediate >= 0x800000 ? immediate - 0x1000000 : immediate
                return offset + 8 + signed * 4
            }
            if let target = try branch(0) { rows.append("entryOffset = \(target)") }
            if size <= 256 * 1024, let target = try branch(0xc0), target >= 0 {
                rows += ["multibootLayout = possible", "ramEntryOffset = \(target)"]
            }
            rows += ["unitCode = \(bytes[0xb3])", "deviceType = \(bytes[0xb4])"]
            let checksum = bytes[0xa0...0xbc].reduce(UInt8(0)) { $0 &- $1 } &- 0x19
            partial = checksum != bytes[0xbd]
            rows += ["title = \(text(0xa0, 12).debugDescription)", "gameCode = \(text(0xac, 4).debugDescription)",
                     "maker = \(text(0xb0, 2).debugDescription)", "version = \(bytes[0xbc])",
                     "headerChecksumValid = \(!partial)"]
        case "nds":
            return try OfflineImage(file).nintendoDS(source)
        case "z64", "n64", "v64":
            guard bytes.count >= 64 else { throw invalid }
            format = "Nintendo 64"
            let unit: Int
            switch try number(0, 4) {
            case 0x80371240: unit = 1
            case 0x37804012: unit = 2
            case 0x40123780: unit = 4
            default: throw invalid
            }
            if unit > 1 {
                for start in stride(from: 0, to: 64, by: unit) {
                    bytes[start..<(start + unit)].reverse()
                }
            }
            rows += ["byteSwapUnit = \(unit)", "title = \(text(32, 20).debugDescription)",
                     "countryCode = \(bytes[62])", "version = \(bytes[63])",
                     "crc1 = \(try number(16, 4))", "crc2 = \(try number(20, 4))"]
        case "gen":
            guard bytes.count >= 512, text(256, 4) == "SEGA" else { throw invalid }
            format = "Sega Mega Drive"
            let reset = try number(4, 4), romStart = try number(416, 4), romEnd = try number(420, 4)
            let ramStart = try number(424, 4), ramEnd = try number(428, 4)
            rows += ["initialSP = \(try number(0, 4))", "resetPC = \(reset)", "resetPCBus = \(reset & 0xffffff)"]
            for (name, value) in [("romStart", romStart), ("romEnd", romEnd), ("ramStart", ramStart), ("ramEnd", ramEnd)] {
                rows += ["\(name) = \(value)", "\(name)Bus = \(value & 0xffffff)"]
            }
            let end = UInt64(romEnd & 0xffffff) + 1
            if end != size || romStart & 0xffffff != 0 || end < 512 { partial = true }
            let stop = max(512, min(end, size) & ~UInt64(1))
            let computed = try checksum(file, range: 512..<stop, words: true)
            let matches = computed == (try number(398, 2))
            if !matches { partial = true }
            rows += ["computedChecksum = \(computed)", "checksumValid = \(matches)"]
            rows += ["console = \(text(256, 16).debugDescription)", "title = \(text(288, 48).debugDescription)",
                     "internationalTitle = \(text(336, 48).debugDescription)", "product = \(text(384, 14).debugDescription)",
                     "region = \(text(496, 16).debugDescription)", "checksum = \(try number(398, 2))"]
        default: throw CocoaError(.fileReadUnsupportedScheme)
        }
        return ArtifactInspection(format: format, groups: [.init(key: "header", rows: rows)], incomplete: partial)
    }
}
