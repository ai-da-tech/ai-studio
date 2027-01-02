import Foundation

/// Offline EventPipe NetTrace (.nettrace) versions 4 and 5. Walks the FastSerialization object stream,
/// decodes event headers and metadata events, counts events by provider and event and lost events from
/// per-thread sequence gaps. Event payloads and stacks are not decoded.
enum NetTrace {
    static let maxBlock: UInt64 = 64 << 20
    static let maxRead: UInt64 = 1 << 30
    static let maxRows = 5000

    struct Reader {
        let data: Data
        var at: Int
        var ok = true
        init(_ data: Data, _ at: Int = 0) { self.data = data; self.at = at }
        mutating func bytes(_ count: Int) -> Data? {
            guard ok, count >= 0, at + count <= data.count else { ok = false; return nil }
            defer { at += count }
            return data[(data.startIndex + at)..<(data.startIndex + at + count)]
        }
        mutating func u(_ width: Int) -> UInt64 {
            guard let raw = bytes(width) else { return 0 }
            return raw.reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        mutating func varint() -> UInt64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while ok, shift < 64 {
                let byte = u(1)
                value |= (byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            ok = false
            return value
        }
        mutating func utf16z() -> String {
            var units = [UInt16]()
            while ok, units.count < 1024 {
                let unit = UInt16(u(2))
                if unit == 0 { break }
                units.append(unit)
            }
            return String(decoding: units, as: UTF16.self)
        }
    }

    struct EventType { var provider: String; var name: String; var id: UInt64; var version: UInt64; var level: UInt64 }

    static func isNetTrace(_ file: FileHandle) throws -> Bool {
        try file.seek(toOffset: 0)
        return try file.read(upToCount: 8) == Data("Nettrace".utf8)
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        var position: UInt64 = 0, budget = maxRead
        func read(_ count: UInt64) throws -> Data? {
            guard count <= budget, position <= size, count <= size - position else { return nil }
            try file.seek(toOffset: position)
            let data = try file.read(upToCount: Int(count)) ?? Data()
            guard data.count == Int(count) else { return nil }
            budget -= count; position += count
            return data
        }
        func u32(_ data: Data) -> UInt64 { var r = Reader(data); return r.u(4) }

        guard try read(8) == Data("Nettrace".utf8), let length = try read(4), u32(length) == 20,
              try read(20) == Data("!FastSerialization.1".utf8) else { throw invalid }

        var incomplete = false
        var header = ["format = NetTrace"], typeIDs = [UInt64: EventType]()
        var blocks = [String: Int](), events = 0, metadataEvents = 0, lost: UInt64 = 0, unknownEvents = 0
        var counts = [UInt64: Int](), lastSequence = [UInt64: UInt64]()
        var minTime = UInt64.max, maxTime: UInt64 = 0, frequency: UInt64 = 0, sawEnd = false

        objects: while true {
            guard let tag = try read(1)?.first else { incomplete = true; break }
            if tag == 1 { sawEnd = true; break }  // NullReference ends the stream.
            // BeginPrivateObject, then the type object: BeginPrivateObject, NullReference, versions, name, EndObject.
            guard tag == 5, let type = try read(14), type[type.startIndex] == 5, type[type.startIndex + 1] == 1 else {
                incomplete = true; header.append("stream = unexpectedTag(\(tag))"); break
            }
            var typeReader = Reader(type, 2)
            let version = typeReader.u(4), _ = typeReader.u(4), nameLength = typeReader.u(4)
            guard nameLength <= 64, let nameData = try read(nameLength), try read(1)?.first == 6 else { incomplete = true; break }
            let name = String(decoding: nameData, as: UTF8.self)

            if name == "Trace" {
                guard let payload = try read(48), try read(1)?.first == 6 else { incomplete = true; break }
                var r = Reader(payload)
                let parts = (0..<8).map { _ in r.u(2) }
                let _ = r.u(8)
                frequency = r.u(8)
                let pointerSize = r.u(4), processID = r.u(4), processors = r.u(4), samplingRate = r.u(4)
                header += ["version = \(version)" + ([4, 5].contains(version) ? "" : " unsupported"),
                           String(format: "startTime = %04d-%02d-%02dT%02d:%02d:%02d.%03dZ", parts[0], parts[1], parts[3], parts[4], parts[5], parts[6], parts[7]),
                           "pointerSize = \(pointerSize)", "processID = \(processID)", "processors = \(processors)",
                           "timestampFrequency = \(frequency)", "cpuSamplingRate = \(samplingRate)"]
                if ![4, 5].contains(version) { incomplete = true; break }
                continue
            }

            guard let sizeData = try read(4) else { incomplete = true; break }
            let blockSize = u32(sizeData)
            position = (position + 3) & ~3  // Block content is aligned to four bytes from the stream start.
            guard blockSize <= maxBlock, let block = try read(blockSize), try read(1)?.first == 6 else {
                incomplete = true; header.append("block \(name) = unreadable"); break
            }
            blocks[name, default: 0] += 1
            switch name {
            case "EventBlock", "MetadataBlock":
                var r = Reader(block)
                let headerSize = Int(r.u(2)), flags = r.u(2)
                guard headerSize >= 4, headerSize <= block.count else { incomplete = true; continue }
                r.at = headerSize
                let compressed = flags & 1 != 0
                // Compressed headers carry deltas from the previous event in the same block.
                var metadataID: UInt64 = 0, sequence: UInt64 = 0, captureThread: UInt64 = 0, timestamp: UInt64 = 0
                var payloadSize: UInt64 = 0
                while r.ok, r.at < block.count {
                    if compressed {
                        let bits = r.u(1)
                        if bits & 1 != 0 { metadataID = r.varint() }
                        if bits & 2 != 0 {
                            sequence &+= r.varint() &+ 1; captureThread = r.varint(); _ = r.varint()
                        } else if metadataID != 0 { sequence &+= 1 }
                        if bits & 4 != 0 { _ = r.varint() }
                        if bits & 8 != 0 { _ = r.varint() }
                        timestamp &+= r.varint()
                        if bits & 16 != 0 { _ = r.bytes(16) }
                        if bits & 32 != 0 { _ = r.bytes(16) }
                        if bits & 128 != 0 { payloadSize = r.varint() }
                    } else {
                        let start = r.at
                        _ = r.u(4); metadataID = r.u(4) & 0x7fff_ffff; sequence = r.u(4); _ = r.u(8)
                        captureThread = r.u(8); _ = r.u(4); _ = r.u(4); timestamp = r.u(8)
                        _ = r.bytes(32); payloadSize = r.u(4)
                        if r.ok, r.at - start != 80 { r.ok = false }
                    }
                    guard r.ok, payloadSize <= UInt64(block.count - r.at), let payload = r.bytes(Int(payloadSize)) else { break }
                    if !compressed { r.at = (r.at + 3) & ~3 }
                    if name == "MetadataBlock" {
                        metadataEvents += 1
                        var p = Reader(payload)
                        let id = p.u(4), provider = p.utf16z(), eventID = p.u(4), eventName = p.utf16z()
                        _ = p.u(8)
                        let eventVersion = p.u(4), level = p.u(4)
                        if p.ok { typeIDs[id] = EventType(provider: provider, name: eventName, id: eventID, version: eventVersion, level: level) }
                        continue
                    }
                    events += 1
                    if timestamp > 0 { minTime = min(minTime, timestamp); maxTime = max(maxTime, timestamp) }
                    if typeIDs[metadataID] == nil { unknownEvents += 1 }
                    counts[metadataID, default: 0] += 1
                    if let last = lastSequence[captureThread], sequence > last &+ 1 { lost += sequence - last - 1 }
                    lastSequence[captureThread] = sequence
                }
                if !r.ok || r.at != block.count { incomplete = true }
            case "SPBlock":
                // A sequence point restates every thread's last sequence number.
                var r = Reader(block)
                _ = r.u(8)
                let threads = r.u(4)
                for _ in 0..<min(threads, 100_000) {
                    let thread = r.u(8), sequence = r.u(4)
                    guard r.ok else { incomplete = true; break }
                    if let last = lastSequence[thread], sequence > last { lost += sequence - last }
                    lastSequence[thread] = sequence
                }
            default:
                break
            }
        }
        if !sawEnd { incomplete = true }

        header += ["blocks = " + blocks.keys.sorted().map { "\($0):\(blocks[$0]!)" }.joined(separator: ","),
                   "events = \(events)", "metadataEvents = \(metadataEvents)", "lostEvents = \(lost)"]
        if unknownEvents > 0 { header.append("eventsWithoutMetadata = \(unknownEvents)") }
        if events > 0, minTime <= maxTime {
            header.append("timestamps = \(minTime)..\(maxTime)")
            if frequency > 0 { header.append(String(format: "durationSeconds = %.3f", Double(maxTime - minTime) / Double(frequency))) }
        }
        header.append("payloads = notDecoded")

        var providers = [String: Int]()
        for (id, count) in counts { providers[typeIDs[id]?.provider ?? "unknown", default: 0] += count }
        let providerRows = providers.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key.debugDescription) events=\($0.value)" }
        let eventRows = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { id, count in
            guard let type = typeIDs[id] else { return "metadata \(id) unknown count=\(count)" }
            return "\(type.provider.debugDescription) \((type.name.isEmpty ? "event\(type.id)" : type.name).debugDescription) id=\(type.id) version=\(type.version) level=\(type.level) count=\(count)"
        }
        if providerRows.count > maxRows || eventRows.count > maxRows { incomplete = true }
        var groups: [ArtifactInspection.Group] = [.init(key: "header", rows: header)]
        if !providerRows.isEmpty { groups.append(.init(key: "providers", rows: Array(providerRows.prefix(maxRows)))) }
        if !eventRows.isEmpty { groups.append(.init(key: "eventTypes", rows: Array(eventRows.prefix(maxRows)))) }
        return ArtifactInspection(format: "NetTrace", groups: groups, incomplete: incomplete)
    }
}
