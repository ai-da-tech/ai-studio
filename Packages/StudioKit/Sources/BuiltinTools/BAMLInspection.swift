import Foundation

/// Compiled WPF XAML (BAML). Records are walked in order and only the name tables are shown:
/// property values, text and converter arguments are counted, never displayed or evaluated.
enum BAMLInspection {
    static let maximumBytes = 16 * 1024 * 1024
    static let maximumRecords = 200_000
    static let maximumRows = 5000

    struct Document {
        var versions = ""
        var records = 0
        var elements = 0
        var maximumDepth = 0
        var root: String?
        var ended = false
        var stop: String?
        var assemblies = [String]()
        var types = [String]()
        var attributes = [String]()
        var strings = [String]()
        var namespaces = [String]()
        var counts = [String: Int]()
        var rowsDropped = false
        var incomplete: Bool { !ended || stop != nil || rowsDropped }
    }

    /// Payload sizes of fixed records; every type not listed here and not in `sized` stops the walk.
    private static let fixed: [UInt8: Int] = [
        1: 6, 2: 0, 3: 3, 4: 0, 7: 2, 8: 0, 9: 2, 10: 0, 11: 2, 12: 0, 13: 2, 14: 0,
        33: 4, 34: 4, 35: 6, 37: 4, 39: 9, 40: 9, 41: 0, 42: 0, 43: 0, 44: 2, 45: 4, 46: 2,
        48: 3, 49: 0, 50: 2, 53: 8, 54: 4, 55: 3, 56: 4,
    ]
    /// Records whose size follows the type as a 7-bit encoded length that counts itself.
    private static let sized: Set<UInt8> = [5, 6, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 27, 28, 29, 30, 31, 32, 36, 38, 51, 52]
    private static let counted: [UInt8: String] = [
        5: "properties", 6: "properties", 33: "properties", 34: "properties", 35: "properties", 36: "properties",
        15: "text", 16: "text", 17: "text", 51: "text", 18: "events", 19: "events", 45: "connectionIds",
        38: "keys", 39: "keys", 40: "keys", 48: "staticResources", 55: "staticResources", 56: "staticResources", 37: "deferredBlocks",
    ]

    static func read(_ data: Data) -> Document {
        let bytes = [UInt8](data.prefix(maximumBytes))
        var document = Document()
        var cursor = 0
        func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, count <= bytes.count - cursor else { return nil }
            defer { cursor += count }
            return bytes[cursor..<(cursor + count)]
        }
        func number(_ slice: ArraySlice<UInt8>) -> Int { slice.reversed().reduce(0) { $0 << 8 | Int($1) } }
        func encoded() -> Int? {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard let byte = take(1)?.first, shift < 28 || byte <= 7 else { return nil }
                value |= Int(byte & 127) << shift
                if byte < 128 { return value }
            }
            return nil
        }
        func text() -> String? {
            guard let length = encoded(), let slice = take(length) else { return nil }
            return String(decoding: slice, as: UTF8.self)
        }
        func word() -> Int? { take(2).map(number) }
        func add(_ row: String, to list: inout [String]) {
            if list.count < maximumRows { list.append(row) } else { document.rowsDropped = true }
        }

        guard let signatureLength = take(4).map(number), signatureLength == 12,
              let signature = take(12), String(data: Data(signature), encoding: .utf16LittleEndian) == "MSBAML",
              let versions = take(12) else {
            document.stop = "signature"
            return document
        }
        let parts = stride(from: 0, to: 12, by: 4).map { index -> String in
            let slice = versions.dropFirst(index)
            return "\(number(slice.prefix(2))).\(number(slice.dropFirst(2).prefix(2)))"
        }
        document.versions = "reader=\(parts[0]) updater=\(parts[1]) writer=\(parts[2])"

        var typeNames = [Int: String]()
        var depth = 0
        while cursor < bytes.count, !document.ended {
            let start = cursor
            guard document.records < maximumRecords else { document.stop = "recordLimit"; break }
            let type = bytes[cursor]
            cursor += 1
            let end: Int
            if let width = fixed[type] {
                end = cursor + width
            } else if sized.contains(type) {
                let sizeStart = cursor
                guard let size = encoded(), size >= cursor - sizeStart else { document.stop = "size at \(start)"; break }
                end = sizeStart + size
            } else {
                document.stop = "unsupported(\(type)) at \(start)"
                break
            }
            guard end <= bytes.count else { document.stop = "truncated at \(start)"; break }
            document.records += 1
            if let key = counted[type] { document.counts[key, default: 0] += 1 }
            switch type {
            case 2: document.ended = true
            case 3, 48:
                let id = number(bytes[cursor..<(cursor + 2)])
                document.elements += 1
                depth += 1
                document.maximumDepth = max(document.maximumDepth, depth)
                if document.root == nil { document.root = typeNames[id] ?? known(id) }
            case 4, 49: depth = max(0, depth - 1)
            case 20:
                if let prefix = text(), let namespace = text(), let count = word(), cursor + count * 2 <= end {
                    let ids = (0..<count).compactMap { _ in word() }.map(String.init).joined(separator: ",")
                    add("xmlns\(prefix.isEmpty ? "" : ":" + prefix) = \(namespace.debugDescription) assemblies=[\(ids)]", to: &document.namespaces)
                }
            case 27:
                if let namespace = text(), let clr = text(), let assembly = word() {
                    add("mapping \(namespace.debugDescription) clr=\(clr.debugDescription) assembly=\(assembly)", to: &document.namespaces)
                }
            case 28:
                if let id = word(), let name = text() { add("id=\(id) \(name.debugDescription)", to: &document.assemblies) }
            case 29, 30:
                if let id = word(), let assembly = word(), let name = text() {
                    typeNames[id] = name
                    add("id=\(id) \(name.debugDescription) assembly=\(assembly & 0x0fff)", to: &document.types)
                }
            case 31:
                if let id = word(), let owner = word(), take(1) != nil, let name = text() {
                    add("id=\(id) \(name.debugDescription) owner=\(typeNames[owner] ?? known(owner))", to: &document.attributes)
                }
            case 32:
                if let id = word(), let value = text() { add("id=\(id) \(value.debugDescription)", to: &document.strings) }
            default: break
            }
            cursor = end
        }
        if !document.ended, document.stop == nil, bytes.count < data.count { document.stop = "byteLimit" }
        return document
    }

    /// Framework types are negative 16-bit ids into WPF's known-type table.
    private static func known(_ id: Int) -> String { id >= 0x8000 ? "known(\(id - 0x10000))" : "type(\(id))" }

    static func summary(_ document: Document) -> String {
        var row = "root=\(document.root ?? "none") records=\(document.records) elements=\(document.elements) types=\(document.types.count)"
        if let stop = document.stop { row += " stop=\(stop)" } else if !document.ended { row += " stop=noDocumentEnd" }
        return row
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        let document = read(data)
        guard !document.versions.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let order = ["properties", "text", "events", "connectionIds", "keys", "staticResources", "deferredBlocks"]
        var facts = ["versions = \(document.versions)", "bytes = \(size)", "records = \(document.records)",
                     "elements = \(document.elements) maximumDepth=\(document.maximumDepth)",
                     "root = \(document.root ?? "none")", "documentEnd = \(document.ended ? "yes" : "no")"]
        facts += order.map { "\($0) = \(document.counts[$0] ?? 0)" }
        if let stop = document.stop { facts.append("stop = \(stop)") }
        facts.append("scope = name tables only; property values and text are not shown")
        let groups: [ArtifactInspection.Group] = [
            .init(key: "header", rows: facts), .init(key: "assemblies", rows: document.assemblies),
            .init(key: "types", rows: document.types), .init(key: "attributes", rows: document.attributes),
            .init(key: "strings", rows: document.strings), .init(key: "namespaces", rows: document.namespaces),
        ].filter { !$0.rows.isEmpty }
        return ArtifactInspection(format: "WPF BAML", groups: groups, incomplete: document.incomplete)
    }
}

/// The name index of a .NET resource set (`.resources`) and, for v2 stream and byte-array values, their bytes.
enum DotNetResourceSet {
    struct Entry { let name: String; let offset: Int; let code: Int; let payload: Range<Int>? }
    struct Index { let version: Int; let types: Int; let dataStart: Int; let entries: [Entry] }

    static func index(_ bytes: Data) throws -> Index {
        let invalid = CocoaError(.fileReadCorruptFile)
        let bytes = bytes.startIndex == 0 ? bytes : Data(bytes)
        var cursor = 0
        func word() throws -> Int {
            guard cursor >= 0, cursor <= bytes.count - 4 else { throw invalid }
            defer { cursor += 4 }
            return bytes[cursor..<(cursor + 4)].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        func length() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard cursor >= 0, cursor < bytes.count else { throw invalid }
                let byte = bytes[cursor]
                cursor += 1
                guard shift < 28 || byte <= 7 else { throw invalid }
                value |= Int(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw invalid
        }
        guard try word() == 0xbeefcace, try word() >= 1 else { throw invalid }
        let headerSize = try word()
        cursor += headerSize
        let version = try word(), count = try word(), types = try word()
        guard (1...2).contains(version), count <= 5000, types <= 5000 else { throw invalid }
        for _ in 0..<types {
            let width = try length()
            guard width <= bytes.count - cursor else { throw invalid }
            cursor += width
        }
        cursor = (cursor + 7) / 8 * 8 + count * 4
        var positions = [Int]()
        for _ in 0..<count { positions.append(try word()) }
        let dataStart = try word(), namesStart = cursor
        guard dataStart >= namesStart, dataStart <= bytes.count else { throw invalid }
        var entries = [Entry]()
        var nameBudget = 1024 * 1024
        for position in positions {
            try Task.checkCancellation()
            cursor = namesStart + position
            let width = try length()
            guard width.isMultiple(of: 2), width <= min(8192, nameBudget), width <= dataStart - cursor - 4,
                  let name = String(data: bytes[cursor..<(cursor + width)], encoding: .utf16LittleEndian) else { throw invalid }
            nameBudget -= width
            cursor += width
            let offset = try word()
            cursor = dataStart + offset
            let code = version == 2 ? try length() : -1
            guard dataStart + offset < bytes.count else { throw invalid }
            // ResourceTypeCode.ByteArray (0x20) and Stream (0x21) carry a 4-byte length and the bytes.
            var payload: Range<Int>?
            if code == 0x20 || code == 0x21, let size = try? word(), size <= bytes.count - cursor { payload = cursor..<(cursor + size) }
            entries.append(Entry(name: name, offset: dataStart + offset, code: code, payload: payload))
        }
        return Index(version: version, types: types, dataStart: dataStart, entries: entries)
    }

    /// One summary row per `.baml` stream in the set; unreadable streams mark the result incomplete.
    static func bamlRows(_ bytes: Data, index: Index, prefix: String = "") -> (rows: [String], incomplete: Bool) {
        let bytes = bytes.startIndex == 0 ? bytes : Data(bytes)
        var rows = [String](), incomplete = false
        for entry in index.entries where entry.name.lowercased().hasSuffix(".baml") {
            guard let payload = entry.payload else {
                rows.append("\(prefix)\(entry.name.debugDescription) payload=unreadable")
                incomplete = true
                continue
            }
            let document = BAMLInspection.read(bytes.subdata(in: payload))
            incomplete = incomplete || document.incomplete
            rows.append("\(prefix)\(entry.name.debugDescription) " + BAMLInspection.summary(document))
        }
        return (rows, incomplete)
    }
}
