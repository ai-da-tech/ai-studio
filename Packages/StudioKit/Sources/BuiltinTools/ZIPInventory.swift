import Foundation

/// Read single-disk ZIP and ZIP64 metadata. Never use entry names as local paths.
enum ZIPInventory {
    static func isLiteralMemberPath(_ path: String) -> Bool {
        // unzip interprets ASCII syntax even when a combining mark follows it.
        let scalars = path.unicodeScalars
        guard path.utf8.count <= 4096, scalars.first != "-",
              !scalars.contains(where: { "*?[]\\\r\n\0".unicodeScalars.contains($0) }) else { return false }
        return scalars.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".unicodeScalars) && !$0.elementsEqual("..".unicodeScalars)
        }
    }

    /// Callers must check uniqueness in the archive index before selecting a member.
    static func readMember(_ path: String, from url: URL, timeout: Duration, limit: Int = 1_048_576) async throws -> Data {
        guard isLiteralMemberPath(path) else { throw CocoaError(.fileReadCorruptFile) }
        let result = try await ProcessRunner.run("/usr/bin/unzip", ["-p", url.path, path],
                                                 timeout: timeout, limit: limit, retainData: true)
        guard !result.timedOut, result.status == 0, let data = result.completeData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    /// The listing is in local-header order, which can differ from central-directory order.
    static func readMetadata(_ path: String, from url: URL, directory: Directory?,
                             timeout: Duration = .seconds(5), limit: Int = 1_048_576) async throws -> Data {
        guard let directory else {
            return try await readMember(path, from: url, timeout: timeout, limit: limit)
        }
        let matches = directory.entries.filter { $0.matches(path) }
        if matches.isEmpty && !directory.complete {
            // Keep metadata beyond the display limit available in partial reports.
            return try await readMember(path, from: url, timeout: timeout, limit: limit)
        }
        guard matches.count == 1, let entry = matches.first else { throw CocoaError(.fileReadCorruptFile) }
        return try await entry.read(from: url, timeout: timeout, limit: limit)
    }

    struct Entry {
        let path: String
        let bytes: UInt64
        let row: String

        func matches(_ name: String) -> Bool {
            path.utf8.elementsEqual(name.utf8)
        }

        func read(from url: URL, timeout: Duration, limit: Int = 1_048_576) async throws -> Data {
            guard bytes <= limit else { throw CocoaError(.fileReadTooLarge) }
            let data = try await ZIPInventory.readMember(path, from: url, timeout: timeout, limit: limit)
            guard data.count == bytes else { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
    }

    struct Directory {
        let entries: [Entry]
        let count: Int

        var complete: Bool { entries.count == count }
        var rows: [String] { entries.map(\.row) }

        /// Keep report rows in directory order. tar lists local headers in physical order.
        func inListingOrder(_ members: [Substring]) -> [Entry]? {
            guard complete, members.count == count else { return nil }
            if zip(entries, members).allSatisfy({ $0.path.utf8.elementsEqual($1.utf8) }) { return entries }
            var byName = Dictionary(grouping: entries.reversed(), by: { Data($0.path.utf8) })
            var ordered = [Entry]()
            for member in members {
                guard let entry = byName[Data(member.utf8)]?.popLast() else { return nil }
                ordered.append(entry)
            }
            return ordered
        }
    }

    static func directory(at url: URL) throws -> Directory? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try directory(file)
    }

    static func directory(_ file: FileHandle) throws -> Directory? {
        try directory(length: file.seekToEnd()) { offset, size in
            try file.seek(toOffset: offset)
            return try file.read(upToCount: size)
        }
    }

    static func directory(_ data: Data) throws -> Directory? {
        try directory(length: UInt64(data.count)) { offset, size in
            data.subdata(in: Int(offset)..<(Int(offset) + size))
        }
    }

    private static func directory(length: UInt64, read: (UInt64, Int) throws -> Data?) throws -> Directory? {
        let tailSize = Int(min(length, 65_535 + 22))
        guard tailSize >= 22, let tail = try read(length - UInt64(tailSize), tailSize), tail.count == tailSize,
              let end = stride(from: tailSize - 22, through: 0, by: -1).first(where: {
                  tail[$0] == 0x50 && tail.zip32($0) == 0x06054b50 && $0 + 22 + tail.zip16($0 + 20) == tailSize
              }), tail.zip32(end + 4) == 0 else { return nil }
        var boundary = length - UInt64(tailSize - end)
        var count = UInt64(tail.zip16(end + 10))
        var size = UInt64(tail.zip32(end + 12)), offset = UInt64(tail.zip32(end + 16))
        let local = UInt64(tail.zip16(end + 8))
        if count == 65535 || local == 65535 || size == 0xffffffff || offset == 0xffffffff || offset + size != boundary {
            guard boundary >= 76, let locator = try read(boundary - 20, 20), locator.count == 20,
                  locator.zip32(0) == 0x07064b50, locator.zip32(4) == 0, locator.zip32(16) == 1 else { return nil }
            let start = locator.zip64(8)
            guard start <= boundary - 76, let record = try read(start, 56), record.count == 56,
                  record.zip32(0) == 0x06064b50, record.zip64(4) == boundary - start - 32,
                  record.zip64(16) == 0, record.zip64(24) == record.zip64(32),
                  local == 65535 || local == record.zip64(32), count == 65535 || count == record.zip64(32),
                  size == 0xffffffff || size == record.zip64(40),
                  offset == 0xffffffff || offset == record.zip64(48) else { return nil }
            count = record.zip64(32)
            size = record.zip64(40)
            offset = record.zip64(48)
            boundary = start
        } else if count != local { return nil }
        guard size <= 16 * 1024 * 1024, size <= boundary, offset == boundary - size, count <= size / 47 else { return nil }
        if count == 0 { return size == 0 ? Directory(entries: [], count: 0) : nil }
        guard let directory = try read(offset, Int(size)), directory.count == Int(size) else { return nil }
        return entries(directory, count: Int(count))
    }

    static func entries(_ directory: Data, count: Int) -> Directory? {
        var cursor = 0, entries = [Entry]()
        var remaining = 2_000_000
        for index in 0..<count {
            guard cursor + 46 <= directory.count, directory.zip32(cursor) == 0x02014b50,
                  directory.zip16(cursor + 34) == 0 else { return nil }
            var packed = UInt64(directory.zip32(cursor + 20)), bytes = UInt64(directory.zip32(cursor + 24))
            let nameLength = directory.zip16(cursor + 28)
            let start = cursor + 46, end = start + nameLength
            let next = end + directory.zip16(cursor + 30) + directory.zip16(cursor + 32)
            guard nameLength > 0, next <= directory.count else { return nil }
            let largeOffset = directory.zip32(cursor + 42) == 0xffffffff
            if packed == 0xffffffff || bytes == 0xffffffff || largeOffset {
                let limit = end + directory.zip16(cursor + 30)
                var field = end, found = false
                while field < limit {
                    guard field + 4 <= limit else { return nil }
                    let length = directory.zip16(field + 2)
                    guard field + 4 + length <= limit else { return nil }
                    if directory.zip16(field) == 1 {
                        let required = [bytes == 0xffffffff, packed == 0xffffffff, largeOffset].filter { $0 }.count * 8
                        guard !found, length >= required else { return nil }
                        found = true
                        var value = field + 4
                        if bytes == 0xffffffff { bytes = directory.zip64(value); value += 8 }
                        if packed == 0xffffffff { packed = directory.zip64(value) }
                    }
                    field += 4 + length
                }
                guard found else { return nil }
            }
            if index < 5000 {
                guard let name = String(data: directory[start..<end], encoding: .utf8) else { return nil }
                let row = "#\(index + 1) bytes=\(bytes) compressed=\(packed) method=\(directory.zip16(cursor + 10)) \(name.debugDescription)"
                remaining -= row.utf8.count
                guard remaining >= 0 else { return nil }
                entries.append(Entry(path: name, bytes: bytes, row: row))
            }
            cursor = next
        }
        return cursor == directory.count ? Directory(entries: entries, count: count) : nil
    }
}

private extension Data {
    func zip64(_ i: Int) -> UInt64 { UInt64(zip32(i)) | (UInt64(zip32(i + 4)) << 32) }
    func zip16(_ i: Int) -> Int { Int(self[i]) | (Int(self[i + 1]) << 8) }
    func zip32(_ i: Int) -> Int { zip16(i) | (zip16(i + 2) << 16) }
}

extension ZIPInventory {
    static func nested(_ url: URL, members: [Substring], entries: [Entry]) async throws -> (rows: [String], incomplete: Bool) {
        let suffixes = [".zip", ".jar", ".war", ".ear", ".whl", ".vsix", ".nupkg", ".hap", ".hsp"]
        var rows = [String](), incomplete = false, attempts = 0, remaining = 1_048_576
        let deadline = ContinuousClock.now + .seconds(10)
        for (index, member) in members.enumerated() {
            let path = String(member)
            let lower = path.lowercased()
            guard suffixes.contains(where: { lower.hasSuffix($0) }) else { continue }
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard (attempts < 8) && left > .zero else { incomplete = true; break }
            attempts += 1
            guard entries[index].matches(path),
                  members.firstIndex(of: member) == members.lastIndex(of: member),
                  let data = try? await entries[index].read(from: url, timeout: min(left, .seconds(3))),
                  let directory = try? Self.directory(data), directory.complete else {
                try Task.checkCancellation()
                incomplete = true
                continue
            }
            let children = directory.rows
            let header = "#\(index + 1) " + path.debugDescription + " entries=\(children.count)"
            let size = children.reduce(header.utf8.count) { $0 + $1.utf8.count + 3 }
            guard size <= remaining else { incomplete = true; break }
            remaining -= size
            rows.append(header)
            rows += children.map { "  " + $0 }
        }
        return (rows, incomplete)
    }
}
