import Foundation
import zlib

/// Offline Ren'Py RPA-2.0/3.0 archive index. The zlib index is read with a data-only pickle subset:
/// any opcode that could import or call code stops parsing. Nothing is extracted.
enum RenPyArchive {
    static let maxIndex = 16 * 1024 * 1024
    static let maxRows = 5000

    static func inspect(_ file: FileHandle) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        guard let head = try file.read(upToCount: 256), let newline = head.firstIndex(of: 10) else { throw invalid }
        let fields = String(decoding: head[..<newline], as: UTF8.self).split(separator: " ").map(String.init)
        guard let version = fields.first, version.hasPrefix("RPA-") else { throw invalid }
        var header = ["version = \(version)"]
        guard ["RPA-2.0", "RPA-3.0"].contains(version) else {
            header.append("index = notRead unsupportedVersion")
            return ArtifactInspection(format: "Ren'Py archive", groups: [.init(key: "header", rows: header)], incomplete: true)
        }
        guard fields.count >= (version == "RPA-3.0" ? 3 : 2), let offset = UInt64(fields[1], radix: 16) else { throw invalid }
        let key = version == "RPA-3.0" ? Int64(fields[2], radix: 16) ?? 0 : 0
        header += ["indexOffset = \(offset)", "key = 0x" + String(key, radix: 16)]
        guard offset > UInt64(newline), offset < size else {
            header.append("index = outOfFile")
            return ArtifactInspection(format: "Ren'Py archive", groups: [.init(key: "header", rows: header)], incomplete: true)
        }
        try file.seek(toOffset: offset)
        let compressed = try file.read(upToCount: Int(min(size - offset, UInt64(maxIndex)))) ?? Data()
        guard let index = inflate(compressed, limit: maxIndex) else {
            header.append("index = undecodable")
            return ArtifactInspection(format: "Ren'Py archive", groups: [.init(key: "header", rows: header)], incomplete: true)
        }
        header.append("indexBytes = \(compressed.count) compressed, \(index.count) decoded")
        var pickle = Pickle(index)
        guard case .dict(let pairs)? = try? pickle.load() else {
            header.append("index = unsupportedPickle")
            return ArtifactInspection(format: "Ren'Py archive", groups: [.init(key: "header", rows: header)], incomplete: true)
        }

        var incomplete = false
        var rows = [String]()
        var outside = 0, pieces = 0
        for (name, value) in pairs {
            guard case .text(let path) = name, case .list(let parts) = value else { incomplete = true; continue }
            for part in parts {
                guard case .tuple(let items) = part, items.count >= 2,
                      case .int(let rawOffset) = items[0], case .int(let rawLength) = items[1] else { incomplete = true; continue }
                pieces += 1
                let start = rawOffset ^ key, length = rawLength ^ key
                var prefix = 0
                if items.count > 2, case .bytes(let data) = items[2] { prefix = data.count }
                let inFile = start >= 0 && length >= 0 && UInt64(start) <= offset && UInt64(length) <= offset - UInt64(start)
                if !inFile { outside += 1; incomplete = true }
                guard rows.count < maxRows else { incomplete = true; continue }
                rows.append("\(path.debugDescription) offset=\(start) length=\(length)"
                    + (prefix > 0 ? " prefix=\(prefix)" : "") + (inFile ? "" : " outOfFile"))
            }
        }
        header += ["files = \(pairs.count)", "ranges = \(pieces)"]
        if outside > 0 { header.append("rangesOutOfFile = \(outside)") }
        return ArtifactInspection(format: "Ren'Py archive",
                                  groups: [.init(key: "header", rows: header), .init(key: "files", rows: rows)],
                                  incomplete: incomplete)
    }

    static func inflate(_ data: Data, limit: Int) -> Data? {
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var input = [UInt8](data)
        var status: Int32 = Z_OK
        input.withUnsafeMutableBufferPointer { source in
            stream.next_in = source.baseAddress
            stream.avail_in = uInt(source.count)
            repeat {
                chunk.withUnsafeMutableBufferPointer { target in
                    stream.next_out = target.baseAddress
                    stream.avail_out = uInt(target.count)
                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    output.append(target.baseAddress!, count: target.count - Int(stream.avail_out))
                }
            } while status == Z_OK && output.count <= limit
        }
        return status == Z_STREAM_END && output.count <= limit ? output : nil
    }

    indirect enum Value { case none, int(Int64), text(String), bytes(Data), list([Value]), tuple([Value]), dict([(Value, Value)]), mark, codecsEncode, emptyBytes }

    /// Data-only pickle reader: containers, integers, strings and bytes, memo. The only global accepted is
    /// _codecs.encode(text, 'latin1') and bytes(), which Python 3 writes for bytes under protocol 2; they are decoded as data, never called.
    struct Pickle {
        let data: [UInt8]
        var at = 0
        var stack = [Value]()
        var memo = [Int: Value]()
        var steps = 0
        init(_ data: Data) { self.data = [UInt8](data) }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= data.count - at else { throw CocoaError(.fileReadCorruptFile) }
            defer { at += count }
            return data[at..<at + count]
        }
        mutating func le(_ count: Int) throws -> Int64 {
            try take(count).reversed().reduce(Int64(0)) { $0 << 8 | Int64($1) }
        }
        mutating func pop() throws -> Value {
            guard let value = stack.popLast() else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }
        mutating func popMark() throws -> [Value] {
            guard let mark = stack.lastIndex(where: { if case .mark = $0 { true } else { false } }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let items = Array(stack[(mark + 1)...])
            stack.removeSubrange(mark...)
            return items
        }
        mutating func addItems(_ items: [Value]) throws {
            switch try pop() {
            case .list(let list): stack.append(.list(list + items))
            case .dict(let pairs):
                guard items.count % 2 == 0 else { throw CocoaError(.fileReadCorruptFile) }
                stack.append(.dict(pairs + stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) }))
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }

        mutating func load() throws -> Value {
            let bad = CocoaError(.fileReadCorruptFile)
            while true {
                steps += 1
                guard steps < 2_000_000 else { throw bad }
                let op = try take(1).first!
                switch op {
                case 0x80: _ = try take(1)
                case 0x95: _ = try take(8)
                case 0x2e: return try pop()
                case 0x28: stack.append(.mark)
                case 0x4e: stack.append(.none)
                case 0x88, 0x89: stack.append(.int(op == 0x88 ? 1 : 0))
                case 0x7d: stack.append(.dict([]))
                case 0x5d: stack.append(.list([]))
                case 0x29: stack.append(.tuple([]))
                case 0x4b: stack.append(.int(try le(1)))
                case 0x4d: stack.append(.int(try le(2)))
                case 0x4a: stack.append(.int(Int64(Int32(truncatingIfNeeded: try le(4)))))
                case 0x8a:
                    let count = Int(try le(1))
                    guard count <= 8 else { throw bad }
                    let bytes = try take(count)
                    var value = bytes.reversed().reduce(Int64(0)) { $0 << 8 | Int64($1) }
                    if count > 0, count < 8, bytes.last! & 0x80 != 0 { value -= Int64(1) << (8 * count) }
                    stack.append(.int(value))
                case 0x8c, 0x58, 0x8d:
                    let count = Int(try le(op == 0x8c ? 1 : op == 0x58 ? 4 : 8))
                    stack.append(.text(String(decoding: try take(count), as: UTF8.self)))
                case 0x55, 0x54, 0x43, 0x42, 0x8e:
                    let count = Int(try le(op == 0x55 || op == 0x43 ? 1 : op == 0x8e ? 8 : 4))
                    let bytes = Data(try take(count))
                    stack.append(op == 0x55 || op == 0x54 ? .text(String(decoding: bytes, as: UTF8.self)) : .bytes(bytes))
                case 0x85, 0x86, 0x87:
                    let count = Int(op - 0x84)
                    guard stack.count >= count else { throw bad }
                    let items = Array(stack.suffix(count))
                    stack.removeLast(count)
                    stack.append(.tuple(items))
                case 0x74: stack.append(.tuple(try popMark()))
                case 0x6c: stack.append(.list(try popMark()))
                case 0x64:
                    let items = try popMark()
                    guard items.count % 2 == 0 else { throw bad }
                    stack.append(.dict(stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) }))
                case 0x61: let item = try pop(); try addItems([item])
                case 0x65: let items = try popMark(); try addItems(items)
                case 0x73: let value = try pop(), key = try pop(); try addItems([key, value])
                case 0x75: let items = try popMark(); try addItems(items)
                case 0x94: guard let top = stack.last else { throw bad }; memo[memo.count] = top
                case 0x71, 0x72:
                    guard let top = stack.last else { throw bad }
                    memo[Int(try le(op == 0x71 ? 1 : 4))] = top
                case 0x68, 0x6a:
                    guard let value = memo[Int(try le(op == 0x68 ? 1 : 4))] else { throw bad }
                    stack.append(value)
                case 0x63:
                    func line() throws -> String {
                        guard let end = data[at...].firstIndex(of: 10) else { throw bad }
                        return String(decoding: try take(end - at + 1).dropLast(), as: UTF8.self)
                    }
                    switch (try line(), try line()) {
                    case ("_codecs", "encode"): stack.append(.codecsEncode)
                    case ("__builtin__", "bytes"), ("builtins", "bytes"): stack.append(.emptyBytes)
                    default: throw bad
                    }
                case 0x93:
                    guard case .text("encode") = try pop(), case .text("_codecs") = try pop() else { throw bad }
                    stack.append(.codecsEncode)
                case 0x52:
                    guard case .tuple(let args) = try pop() else { throw bad }
                    let callable = try pop()
                    if case .emptyBytes = callable, args.isEmpty { stack.append(.bytes(Data())); continue }
                    guard case .codecsEncode = callable, args.count == 2,
                          case .text(let text) = args[0], case .text("latin1") = args[1],
                          text.unicodeScalars.allSatisfy({ $0.value < 256 }) else { throw bad }
                    stack.append(.bytes(Data(text.unicodeScalars.map { UInt8($0.value) })))
                default: throw bad
                }
            }
        }
    }
}
