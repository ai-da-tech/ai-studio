import Foundation

/// Parse only the selected recording. No resolution of link targets or network paths.
struct WindowsInventory {
    private let data: Data
    private let invalid = CocoaError(.fileReadCorruptFile)

    init(_ file: FileHandle) throws {
        let size = try file.seekToEnd()
        guard size > 0, size <= 32 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        try file.seek(toOffset: 0)
        guard let bytes = try file.read(upToCount: Int(size)), bytes.count == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
    }

    private func number(_ offset: Int, _ width: Int = 4) throws -> Int {
        guard offset <= data.count - width else { throw invalid }
        return data[offset..<(offset + width)].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    private func timestamp(_ offset: Int) -> UInt64 {
        data[offset..<(offset + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    func shortcut() throws -> ArtifactInspection {
        let clsid: [UInt8] = [1, 20, 2, 0, 0, 0, 0, 0, 192, 0, 0, 0, 0, 0, 0, 70]
        guard data.count >= 76, try number(0) == 76, data[4..<20].elementsEqual(clsid) else { throw invalid }
        let flags = try number(20)
        let unicode = flags & 128 != 0
        var facts = ["flags = \(flags)", "attributes = \(try number(24))", "unicode = \(unicode)",
                     "creationFILETIME = \(timestamp(28))", "accessFILETIME = \(timestamp(36))",
                     "writeFILETIME = \(timestamp(44))", "targetSizeLow = \(try number(52))",
                     "showCommand = \(try number(60))", "scope = shortcut metadata only"]
        var cursor = 76
        if flags & 1 != 0 {
            let size = try number(cursor, 2)
            cursor += 2
            guard size >= 2, size <= data.count - cursor else { throw invalid }
            let end = cursor + size
            var items = 0
            while cursor < end - 2 {
                let length = try number(cursor, 2)
                guard length >= 2, length <= end - cursor - 2 else { throw invalid }
                cursor += length
                items += 1
            }
            guard cursor == end - 2, try number(cursor, 2) == 0 else { throw invalid }
            cursor = end
            facts.append("targetItems = \(items)")
        }
        if flags & 2 != 0 {
            let size = try number(cursor)
            let header = try number(cursor + 4)
            guard size <= data.count - cursor, header <= size, header == 28 || header >= 36 else { throw invalid }
            let info = try number(cursor + 8)
            for field in stride(from: 12, through: header >= 36 ? 32 : 24, by: 4) {
                let value = try number(cursor + field)
                guard value == 0 || (header..<size).contains(value) else { throw invalid }
            }
            facts += ["linkInfoBytes = \(size)", "linkInfoFlags = \(info)"]
            cursor += size
        }
        var strings = [String]()
        for (index, key) in ["name", "relativePath", "workingDirectory", "arguments", "iconLocation"].enumerated() {
            guard flags & (4 << index) != 0 else { continue }
            let count = try number(cursor, 2)
            cursor += 2
            let length = count * (unicode ? 2 : 1)
            guard length <= data.count - cursor else { throw invalid }
            // Arguments can contain credentials. ANSI code pages are not recorded in the file.
            if unicode, key != "arguments", length <= 8192 {
                guard let text = String(data: data[cursor..<(cursor + length)], encoding: .utf16LittleEndian) else { throw invalid }
                strings.append("\(key) = \(text.debugDescription)")
            } else {
                strings.append("\(key)Bytes = \(length)")
            }
            cursor += length
        }
        var blocks = [String]()
        while true {
            try Task.checkCancellation()
            let size = try number(cursor)
            if size == 0 {
                cursor += 4
                break
            }
            guard size >= 8, size <= data.count - cursor, blocks.count < 1024 else { throw invalid }
            blocks.append("offset=\(cursor) signature=\(try number(cursor + 4)) bytes=\(size)")
            cursor += size
        }
        return ArtifactInspection(format: "Windows Shell Link", groups: [
            .init(key: "header", rows: facts), .init(key: "strings", rows: strings),
            .init(key: "extraBlocks", rows: blocks)
        ], incomplete: cursor != data.count)
    }

    func prefetch() throws -> ArtifactInspection {
        if data.starts(with: "MAM".utf8) {
            guard data.count > 8, [4, 132].contains(data[3]), data[3] == 4 || data.count > 12 else { throw invalid }
            let size = try number(4)
            guard size >= 84 else { throw invalid }
            return ArtifactInspection(format: "Windows Prefetch", groups: [
                .init(key: "header", rows: ["compression = XPRESS Huffman", "declaredBytes = \(size)",
                                           "scope = compressed envelope only"])
            ], incomplete: true)
        }
        guard data.count >= 120, data[4..<8].elementsEqual("SCCA".utf8) else { throw invalid }
        let version = try number(0), declared = try number(12)
        guard [17, 23, 26, 30, 31].contains(version), declared >= 120 else { throw invalid }
        var end = 16
        while end < 76, try number(end, 2) != 0 { end += 2 }
        guard let name = String(data: data[16..<end], encoding: .utf16LittleEndian) else { throw invalid }
        let facts = ["version = \(version)", "executable = \(name.debugDescription)", "hash = \(try number(76))",
                     "bytes = \(data.count)", "declaredBytes = \(declared)", "metrics = \(try number(88))",
                     "traceChains = \(try number(96))", "volumes = \(try number(112))",
                     "scope = file information and run timestamps"]
        let first = version == 17 ? 120 : 128
        let count = version >= 26 ? 8 : 1
        let bound = min(declared, data.count)
        guard first + count * 8 <= bound else { throw invalid }
        var runs = [String]()
        for index in 0..<count {
            let value = timestamp(first + index * 8)
            if value != 0 { runs.append("slot=\(index) filetime=\(value)") }
        }
        var regions = [String]()
        for (label, field, sizeField) in [("filenames", 100, 104), ("volumes", 108, 116)] {
            let offset = try number(field), size = try number(sizeField)
            if size == 0 { continue }
            guard offset >= first + count * 8, offset <= bound, size <= bound - offset else { throw invalid }
            regions.append("\(label) offset=\(offset) bytes=\(size)")
        }
        return ArtifactInspection(format: "Windows Prefetch", groups: [
            .init(key: "header", rows: facts), .init(key: "runs", rows: runs), .init(key: "regions", rows: regions)
        ], incomplete: declared != data.count)
    }
}
