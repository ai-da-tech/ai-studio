import Foundation

/// FileDescriptorSet metadata only. Options, default values and source comments stay private.
enum DescriptorInventory {
    private struct Reader {
        let data: Data
        var position: Int
        let end: Int
        let invalid = CocoaError(.fileReadCorruptFile)

        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard position < end else { throw invalid }
                let byte = data[position]
                position += 1
                guard shift < 63 || byte <= 1 else { throw invalid }
                result |= UInt64(byte & 127) << shift
                if byte < 128 { return result }
            }
            throw invalid
        }

        mutating func next() throws -> (tag: Int, bytes: Range<Int>?, integer: UInt64?) {
            let key = try varint()
            guard key >= 8, key <= UInt32.max else { throw invalid }
            let tag = Int(key >> 3)
            let length: Int
            switch key & 7 {
            case 0:
                return (tag, nil, try varint())
            case 1: length = 8
            case 2:
                let count = try varint()
                guard count <= end - position else { throw invalid }
                let start = position
                position += Int(count)
                return (tag, start..<position, nil)
            case 5: length = 4
            default: throw invalid
            }
            guard length <= end - position else { throw invalid }
            position += length
            return (tag, nil, nil)
        }
    }

    private enum Kind: String {
        case set, file, message, enumeration, service, method, field, value, oneof
        func child(_ tag: Int) -> Kind? {
            switch (self, tag) {
            case (.set, 1): .file
            case (.file, 4), (.message, 3): .message
            case (.file, 5), (.message, 4): .enumeration
            case (.file, 6): .service
            case (.file, 7), (.message, 2), (.message, 6): .field
            case (.message, 8): .oneof
            case (.enumeration, 2): .value
            case (.service, 2): .method
            default: nil
            }
        }
    }

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        guard size > 0, size <= 16 * 1024 * 1024 else { throw invalid }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size)), data.count == size else { throw invalid }
        var rows = [String]()
        var files = 0
        var budget = 100000
        var output = 0
        func visit(_ kind: Kind, _ range: Range<Int>, _ parent: Int?, _ depth: Int) throws {
            try Task.checkCancellation()
            guard depth <= 48 else { throw invalid }
            var reader = Reader(data: data, position: range.lowerBound, end: range.upperBound)
            var name = ""
            var metadata = [String]()
            var children = [(Kind, Range<Int>)]()
            while reader.position < reader.end {
                budget -= 1
                guard budget >= 0 else { throw invalid }
                if budget % 512 == 0 { try Task.checkCancellation() }
                let (tag, bytes, integer) = try reader.next()
                if let child = kind.child(tag) {
                    guard let bytes, children.count < 5000 else { throw invalid }
                    children.append((child, bytes))
                    continue
                }
                if let integer {
                    switch (kind, tag) {
                    case (.field, 3):
                        guard (1...536870911).contains(integer), !(19000...19999).contains(integer) else { throw invalid }
                        metadata.append("number=\(integer)")
                    case (.value, 2):
                        metadata.append("number=\(Int32(truncatingIfNeeded: integer))")
                    case (.field, 4):
                        guard (1...3).contains(integer) else { throw invalid }
                        metadata.append("label=" + ["optional", "required", "repeated"][Int(integer) - 1])
                    case (.field, 5):
                        let types = ["double", "float", "int64", "uint64", "int32", "fixed64", "fixed32",
                                     "bool", "string", "group", "message", "bytes", "uint32", "enum",
                                     "sfixed32", "sfixed64", "sint32", "sint64"]
                        guard (1...UInt64(types.count)).contains(integer) else { throw invalid }
                        metadata.append("kind=" + types[Int(integer) - 1])
                    case (.method, 5), (.method, 6):
                        let side = tag == 5 ? "client" : "server"
                        metadata.append("\(side)Streaming=\(integer != 0)")
                    default: break
                    }
                    continue
                }
                let label: String
                switch (kind, tag) {
                case (_, 1): label = "name"
                case (.file, 2): label = "package"
                case (.file, 3): label = "import"
                case (.file, 12): label = "syntax"
                case (.method, 2): label = "input"
                case (.method, 3): label = "output"
                case (.field, 6): label = "type"
                default: continue
                }
                guard let bytes, bytes.count <= 4096,
                      let text = String(data: data[bytes], encoding: .utf8) else { throw invalid }
                if label == "name" { name = text }
                else { metadata.append("\(label)=\(text.debugDescription)") }
            }
            var index = parent
            if kind != .set {
                guard !name.isEmpty, rows.count < 5000 else { throw invalid }
                index = rows.count
                if kind == .file { files += 1 }
                let owner = parent.map { " parent=\($0)" } ?? ""
                let row = (["id=\(rows.count)\(owner) \(kind.rawValue)=\(name.debugDescription)"] + metadata).joined(separator: " ")
                output += row.utf8.count
                guard output <= 2 * 1024 * 1024 else { throw invalid }
                rows.append(row)
            }
            for (child, bytes) in children { try visit(child, bytes, index, depth + 1) }
        }
        try visit(.set, 0..<data.count, nil, 0)
        guard files > 0 else { throw invalid }
        return ArtifactInspection(format: "Protobuf FileDescriptorSet", groups: [
            .init(key: "header", rows: ["files = \(files)", "declarations = \(rows.count)", "scope = descriptor names and references"]),
            .init(key: "declarations", rows: rows)
        ], incomplete: false)
    }
}
