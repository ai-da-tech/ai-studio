import Compression
import Foundation

/// Offline firmware images: Intel flash descriptor regions, UEFI firmware volumes with their FFS files and sections,
/// UEFI variable stores and AMI NVAR entries. Variable names are listed, values are not. LZMA sections are
/// decompressed in memory (256 MiB in total) and walked; LZMAF86 is also x86-unfiltered; Brotli (EDK2 16-byte size header) is decoded by the system Compression library; EFI and Tiano (EDK2 Decompress.c) are decoded natively; PE32 and TE sections are listed with file ranges for native analysis.
enum UEFIFirmware {
    static let maxImage = 128 << 20
    static let maxRows = 5000
    static let maxDepth = 4
    static let maxDecompressed = 256 << 20

    static let fileTypes: [UInt8: String] = [0x01: "RAW", 0x02: "FREEFORM", 0x03: "SEC_CORE", 0x04: "PEI_CORE", 0x05: "DXE_CORE",
                                             0x06: "PEIM", 0x07: "DRIVER", 0x08: "COMBINED_PEIM_DRIVER", 0x09: "APPLICATION",
                                             0x0a: "MM", 0x0b: "FV_IMAGE", 0x0c: "COMBINED_MM_DXE", 0x0d: "MM_CORE",
                                             0x0e: "MM_STANDALONE", 0x0f: "MM_CORE_STANDALONE", 0xf0: "PAD"]
    static let sectionTypes: [UInt8: String] = [0x01: "COMPRESSION", 0x02: "GUID_DEFINED", 0x03: "DISPOSABLE", 0x10: "PE32",
                                                0x11: "PIC", 0x12: "TE", 0x13: "DXE_DEPEX", 0x14: "VERSION", 0x15: "UI",
                                                0x16: "COMPATIBILITY16", 0x17: "FV_IMAGE", 0x18: "FREEFORM_SUBTYPE_GUID",
                                                0x19: "RAW", 0x1b: "PEI_DEPEX", 0x1c: "MM_DEPEX"]
    static let volumeKinds = ["8C8CE578-8A3D-4F1C-9935-896185C32DD3": "FFS2", "5473C07A-3DCB-4DCA-BD6F-1E9689E7349A": "FFS3",
                              "FFF12B8D-7696-4C8B-A985-2747075B4F50": "NVRAM", "04ADEEAD-61FF-4D31-B6BA-64F8BF901F5A": "AppleBoot"]
    static let guidSections = ["EE4E5898-3914-4259-9D6E-DC7BD79403CF": "LZMA", "A31280AD-481E-41B6-95E8-127F4C984779": "Tiano",
                               "FC1BCDB0-7D31-49AA-936A-A4600D9DD083": "CRC32", "3D532050-5CDA-4FD0-879E-0F7F630D5AFB": "Brotli",
                               "D42AE6BD-1352-4BFB-909A-CA72A6EAE889": "LZMAF86"]
    static let variableStores = ["DDCF3616-3275-4164-98B6-FE85707FFE7D": false, "AAF32C78-947B-439A-A180-2E144EC37792": true]
    static let nvarStore = "CEF5B9A3-476D-497F-9FDC-E98143E0422C"
    static let regionNames = ["Descriptor", "BIOS", "ME", "GbE", "PDR", "DevExp1", "BIOS2", "Microcode", "EC", "DevExp2", "IE",
                              "10GbE1", "10GbE2", "Reserved13", "Reserved14", "PTT"]

    struct Image {
        let data: Data
        func u(_ at: Int, _ width: Int) -> UInt64 {
            guard at >= 0, at + width <= data.count else { return 0 }
            return data[(data.startIndex + at)..<(data.startIndex + at + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        func guid(_ at: Int) -> String {
            guard at >= 0, at + 16 <= data.count else { return "unreadable" }
            let b = Array(data[(data.startIndex + at)..<(data.startIndex + at + 16)])
            let parts = [[3, 2, 1, 0], [5, 4], [7, 6], [8, 9], [10, 11, 12, 13, 14, 15]]
            return parts.map { $0.map { String(format: "%02X", b[$0]) }.joined() }.joined(separator: "-")
        }
        func ucs2(_ at: Int, limit: Int) -> String {
            var units = [UInt16](), p = at
            while p + 2 <= min(data.count, at + limit) {
                let unit = UInt16(u(p, 2)); if unit == 0 { break }
                units.append(unit); p += 2
            }
            return String(decoding: units, as: UTF16.self)
        }
    }

    struct State {
        var regions = [String](), volumes = [String](), files = [String](), handoffs = [String](), variables = [String]()
        var incomplete = false
        var compressed = 0, decompressed = 0, decompressedBytes = 0
        /// Set while walking decompressed content: offsets then point into that buffer, not the file.
        var context = ""
        mutating func add(_ row: String, to path: WritableKeyPath<State, [String]>) {
            if self[keyPath: path].count < maxRows { self[keyPath: path].append(row + context) } else { incomplete = true }
        }
    }

    static func hex(_ value: Int) -> String { "0x" + String(value, radix: 16) }

    /// Reports only when the image holds a flash descriptor or at least one firmware volume with a valid header.
    static func inspect(_ file: FileHandle) throws -> ArtifactInspection? {
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: Int(min(size, UInt64(maxImage)))) ?? Data()
        let image = Image(data: data)
        var state = State()
        if size > UInt64(maxImage) { state.incomplete = true }

        // Intel flash descriptor: signature at 0x10, region table base in FLMAP0.
        if image.u(0x10, 4) == 0x0ff0_a55a {
            let frba = Int(image.u(0x14, 4) >> 16 & 0xff) << 4
            for index in 0..<regionNames.count where frba + 4 * index + 4 <= data.count {
                let value = Int(image.u(frba + 4 * index, 4))
                let base = (value & 0x7fff) << 12, limit = (value >> 16 & 0x7fff) << 12 | 0xfff
                guard base <= limit, value != 0xffff_ffff else { continue }
                state.add("\(regionNames[index]) \(hex(base))-\(hex(limit + 1)) size=\(limit + 1 - base)"
                          + (limit >= data.count ? " outOfFile" : ""), to: \.regions)
            }
        }

        var at = 0
        while at + 56 <= data.count {
            if image.u(at + 40, 4) == 0x4856_465f, let length = volume(image, at, depth: 0, into: &state) {
                at += max(length, 8)
            } else {
                at += 8
            }
        }
        guard !state.regions.isEmpty || !state.volumes.isEmpty else { return nil }

        var summary = ["size = \(size)", "volumes = \(state.volumes.count)", "files = \(state.files.count)",
                       "executableSections = \(state.handoffs.count)", "variables = \(state.variables.count)"]
        if state.decompressed > 0 { summary.append("decompressedSections = \(state.decompressed) LZMA bytes=\(state.decompressedBytes)") }
        if state.compressed > 0 { summary.append("compressedSections = \(state.compressed) notDecompressed") }
        summary.append("variableValues = notShown")
        var groups: [ArtifactInspection.Group] = [.init(key: "firmware", rows: summary)]
        for (key, rows) in [("flashRegions", state.regions), ("volumes", state.volumes), ("files", state.files),
                            ("handoffs", state.handoffs), ("variables", state.variables)] where !rows.isEmpty {
            groups.append(.init(key: key, rows: rows))
        }
        return ArtifactInspection(format: "UEFI firmware", groups: groups, incomplete: state.incomplete)
    }

    /// Parses a firmware volume at `start`; returns its length when the header is valid.
    static func volume(_ image: Image, _ start: Int, depth: Int, into state: inout State) -> Int? {
        let length = image.u(start + 32, 8), headerLength = Int(image.u(start + 48, 2))
        guard image.u(start + 40, 4) == 0x4856_465f, image.u(start + 55, 1) == 2, headerLength >= 56, headerLength % 2 == 0,
              length >= UInt64(headerLength), length <= UInt64(Int.max / 2),
              start + headerLength <= image.data.count else { return nil }
        let checksum = stride(from: 0, to: headerLength, by: 2).reduce(UInt16(0)) { $0 &+ UInt16(image.u(start + $1, 2)) }
        guard checksum == 0 else { return nil }
        let size = Int(length), end = start + size
        let kindGUID = image.guid(start + 16)
        let erased: UInt8 = image.u(start + 44, 4) & 0x800 != 0 ? 0xff : 0
        var row = "\(String(repeating: "  ", count: depth))\(hex(start)) size=\(size) \(volumeKinds[kindGUID] ?? kindGUID)"
        let extOffset = Int(image.u(start + 52, 2))
        var first = start + headerLength
        if extOffset != 0, start + extOffset + 20 <= image.data.count {
            row += " name=\(image.guid(start + extOffset))"
            first = max(first, start + extOffset + Int(image.u(start + extOffset + 16, 4)))
        }
        if let authenticated = variableStores[image.guid(start + headerLength)] {
            row += " variableStore=\(authenticated ? "authenticated" : "plain")"
        }
        if end > image.data.count { row += " outOfFile"; state.incomplete = true }
        state.add(row, to: \.volumes)
        let limit = min(end, image.data.count)

        if variableStores[image.guid(start + headerLength)] != nil {
            variables(image, start + headerLength, limit: limit, into: &state)
            return size
        }
        guard volumeKinds[kindGUID] == "FFS2" || volumeKinds[kindGUID] == "FFS3" || volumeKinds[kindGUID] == "AppleBoot" else { return size }

        var at = (first + 7) & ~7
        while at + 24 <= limit {
            if (0..<24).allSatisfy({ image.data[image.data.startIndex + at + $0] == erased }) { break }
            let attributes = image.u(at + 19, 1), type = UInt8(image.u(at + 18, 1))
            let large = attributes & 1 != 0 && volumeKinds[kindGUID] == "FFS3"
            let fileSize = large ? Int(image.u(at + 24, 8)) : Int(image.u(at + 20, 3))
            let header = large ? 32 : 24
            guard fileSize >= header, at + fileSize <= limit else {
                state.incomplete = true
                state.add("\(hex(at)) unreadable size=\(fileSize)", to: \.files)
                break
            }
            let name = image.guid(at)
            var sections = [String](), uiName: String?
            if type != 0x01, type != 0xf0, type != 0 {
                walk(image, at + header, at + fileSize, depth: depth, sections: &sections, name: &uiName, into: &state)
            }
            if type == 0xf0 {
                // Pad files are counted in the volume, not listed.
            } else {
                var fileRow = "\(String(repeating: "  ", count: depth))\(name) \(fileTypes[type] ?? hex(Int(type))) size=\(fileSize) offset=\(hex(at))"
                if let uiName { fileRow += " name=\(uiName.debugDescription)" }
                if !sections.isEmpty { fileRow += " sections=" + sections.joined(separator: ",") }
                state.add(fileRow, to: \.files)
                if name == nvarStore || type == 0x01 && image.u(at + header, 4) == 0x5241_564e {
                    nvar(image, at + header, limit: at + fileSize, into: &state)
                }
            }
            at = (at + fileSize + 7) & ~7
        }
        return size
    }

    /// Walks a section list; encapsulation sections recurse when their content is stored uncompressed.
    static func walk(_ image: Image, _ start: Int, _ end: Int, depth: Int, sections: inout [String], name: inout String?,
                     into state: inout State) {
        var at = (start + 3) & ~3
        while at + 4 <= end, sections.count < 64 {
            var size = Int(image.u(at, 3)), header = 4
            let type = UInt8(image.u(at + 3, 1))
            if size == 0xff_ffff { size = Int(image.u(at + 4, 4)); header = 8 }
            guard size >= header, at + size <= end else { state.incomplete = true; sections.append("unreadable"); return }
            let body = at + header, bodyEnd = at + size
            var label = sectionTypes[type] ?? hex(Int(type))
            switch type {
            case 0x15: name = image.ucs2(body, limit: min(512, bodyEnd - body))
            case 0x10, 0x12:
                let magic = image.u(body, 2)
                let kind = type == 0x12 ? (magic == 0x5a56 ? "TE" : "TE?") : (magic == 0x5a4d ? "PE32" : "PE32?")
                state.add("\(kind) offset=\(hex(body)) length=\(bodyEnd - body)", to: \.handoffs)
            case 0x17 where depth < maxDepth:
                _ = volume(image, body, depth: depth + 1, into: &state)
            case 0x01:
                let method = image.u(body + 4, 1)
                if method == 0 {
                    walk(image, body + 5, bodyEnd, depth: depth, sections: &sections, name: &name, into: &state)
                } else if method == 1, body + 5 < bodyEnd, depth < maxDepth, state.decompressedBytes < maxDecompressed,
                          let plain = decompress("EFI", image.data.subdata(in: (image.data.startIndex + body + 5)..<(image.data.startIndex + bodyEnd)),
                                                 limit: maxDecompressed - state.decompressedBytes) {
                    label += "(EFI)"
                    state.decompressed += 1
                    state.decompressedBytes += plain.count
                    let outer = state.context
                    state.context = " inTiano@" + hex(at) + outer
                    walk(Image(data: plain), 0, plain.count, depth: depth + 1, sections: &sections, name: &name, into: &state)
                    state.context = outer
                } else { label += "(Tiano)"; state.compressed += 1; state.incomplete = true }
            case 0x02:
                let guid = image.guid(body), dataOffset = Int(image.u(body + 16, 2)), attributes = image.u(body + 18, 2)
                let known = guidSections[guid]
                label += "(\(known ?? guid))"
                // Only content that needs no processing (CRC32, or the processing-required bit clear) is walked.
                if at + dataOffset < bodyEnd, dataOffset >= header + 20, known == "CRC32" || attributes & 1 == 0 {
                    walk(image, at + dataOffset, bodyEnd, depth: depth, sections: &sections, name: &name, into: &state)
                } else if known == "LZMA" || known == "LZMAF86" || known == "Brotli" || known == "Tiano", at + dataOffset < bodyEnd, depth < maxDepth,
                          state.decompressedBytes < maxDecompressed,
                          let plain = decompress(known ?? "", image.data.subdata(in: (image.data.startIndex + at + dataOffset)..<(image.data.startIndex + bodyEnd)),
                                                 limit: maxDecompressed - state.decompressedBytes) {
                    // Offsets of rows found inside are relative to the decompressed buffer, marked by the context suffix.
                    state.decompressed += 1
                    state.decompressedBytes += plain.count
                    let outer = state.context
                    state.context = (known == "Brotli" ? " inBrotli@" : known == "Tiano" ? " inTiano@" : " inLZMA@") + hex(at) + outer
                    walk(Image(data: plain), 0, plain.count, depth: depth + 1, sections: &sections, name: &name, into: &state)
                    state.context = outer
                } else {
                    state.compressed += 1
                    if known == "LZMA" || known == "LZMAF86" || known == "Brotli" || known == "Tiano" { state.incomplete = true }
                }
            default: break
            }
            sections.append(label)
            at = (at + size + 3) & ~3
        }
    }

    /// UEFI variable store: 28-byte header, then 0x55AA-tagged variables aligned to four bytes.
    static func variables(_ image: Image, _ start: Int, limit: Int, into state: inout State) {
        let authenticated = variableStores[image.guid(start)] ?? false
        let storeEnd = min(limit, start + Int(image.u(start + 16, 4)))
        let header = authenticated ? 60 : 32
        var at = start + 28
        while at + header <= storeEnd, image.u(at, 2) == 0x55aa {
            let stateByte = image.u(at + 2, 1), attributes = image.u(at + 4, 4)
            let nameSize = Int(image.u(at + header - 24, 4)), dataSize = Int(image.u(at + header - 20, 4))
            let vendor = image.guid(at + header - 16)
            guard nameSize <= 4096, dataSize <= storeEnd, at + header + nameSize + dataSize <= storeEnd else {
                state.incomplete = true; break
            }
            let name = image.ucs2(at + header, limit: nameSize)
            let status = stateByte == 0x3f ? "added" : stateByte & 0x02 == 0 ? "deleted" : "state=\(hex(Int(stateByte)))"
            state.add("\(name.debugDescription) vendor=\(vendor) attributes=\(attributeNames(attributes)) dataBytes=\(dataSize) \(status)", to: \.variables)
            at = (at + header + nameSize + dataSize + 3) & ~3
        }
    }

    static func attributeNames(_ value: UInt64) -> String {
        let names = [(1, "NV"), (2, "BS"), (4, "RT"), (8, "HW"), (0x10, "AW"), (0x20, "TAW"), (0x40, "AP")]
        let set = names.filter { value & UInt64($0.0) != 0 }.map(\.1)
        return set.isEmpty ? "none" : set.joined(separator: "+")
    }

    /// AMI NVAR entries: "NVAR", size, 24-bit next link and attributes, then a GUID (or GUID index) and the name.
    static func nvar(_ image: Image, _ start: Int, limit: Int, into state: inout State) {
        var at = start
        while at + 10 <= limit, image.u(at, 4) == 0x5241_564e {
            let size = Int(image.u(at + 4, 2)), attributes = image.u(at + 9, 1)
            guard size >= 10, at + size <= limit else { state.incomplete = true; break }
            let flags = [(0x80, "valid"), (0x01, "runtime"), (0x20, "hwError"), (0x40, "authWrite")].filter { attributes & UInt64($0.0) != 0 }.map(\.1)
            var row: String
            if attributes & 0x08 != 0 {
                row = "nvar update dataBytes=\(size - 10)"
            } else {
                var p = at + 10
                let owner: String
                if attributes & 0x04 != 0 { owner = "guid=\(image.guid(p))"; p += 16 } else { owner = "guidIndex=\(image.u(p, 1))"; p += 1 }
                let name: String
                if attributes & 0x02 != 0 {
                    let bytes = image.data[(image.data.startIndex + min(p, at + size))..<(image.data.startIndex + at + size)].prefix { $0 != 0 }
                    name = String(decoding: bytes.prefix(256), as: UTF8.self); p += bytes.count + 1
                } else {
                    name = image.ucs2(p, limit: at + size - p); p += 2 * name.utf16.count + 2
                }
                row = "nvar \(name.debugDescription) \(owner) dataBytes=\(max(0, at + size - p))"
            }
            row += " " + (flags.isEmpty ? "invalid" : flags.joined(separator: ","))
            state.add(row, to: \.variables)
            at += size
        }
    }
}

extension UEFIFirmware {
    /// Section content for a GUID-defined compression, nil when it cannot be decoded within `limit` bytes.
    /// EDK2 Brotli sections start with the decoded size and a scratch size (8 bytes each, little-endian).
    static func decompress(_ kind: String, _ data: Data, limit: Int) -> Data? {
        switch kind {
        case "LZMA": return LZMADecoder.decode(data, limit: limit)
        case "LZMAF86": return LZMADecoder.decode(data, limit: limit).map(LZMADecoder.x86Decode)
        // Standard compression sections are EFI by the spec, but some vendors write Tiano there.
        case "EFI": return TianoDecoder.decode(data, tiano: false, limit: limit) ?? TianoDecoder.decode(data, tiano: true, limit: limit)
        case "Tiano": return TianoDecoder.decode(data, tiano: true, limit: limit) ?? TianoDecoder.decode(data, tiano: false, limit: limit)
        case "Brotli":
            let bytes = [UInt8](data)
            guard bytes.count > 16 else { return nil }
            let size = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[$1]) << UInt64(8 * $1) }
            guard size > 0, size <= UInt64(limit) else { return nil }
            var output = [UInt8](repeating: 0, count: Int(size) + 1)
            let written = bytes[16...].withUnsafeBufferPointer { source in
                compression_decode_buffer(&output, output.count, source.baseAddress!, source.count, nil, COMPRESSION_BROTLI)
            }
            guard written == Int(size) else { return nil }
            return Data(output.prefix(written))
        default: return nil
        }
    }
}
