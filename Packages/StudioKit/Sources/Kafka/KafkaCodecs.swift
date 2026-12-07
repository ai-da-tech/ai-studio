import Compression
import Foundation

/// The compressions a record batch may use. zstd isn't read: macOS has no decoder for it and it isn't ported yet.
public enum KafkaCompression: Int, Sendable {
    case none = 0, gzip = 1, snappy = 2, lz4 = 3, zstd = 4

    public var name: String {
        switch self {
        case .none: "none"
        case .gzip: "gzip"
        case .snappy: "snappy"
        case .lz4: "lz4"
        case .zstd: "zstd"
        }
    }
}

struct KafkaCodecError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum KafkaCodecs {
    static func decompress(_ data: Data, _ compression: KafkaCompression) throws -> Data {
        switch compression {
        case .none: data
        case .gzip: try gunzip(data)
        case .snappy: try snappy(data)
        case .lz4: try lz4Frame(data)
        case .zstd: throw KafkaCodecError(message: "zstd isn't read yet")
        }
    }

    // MARK: - gzip

    /// A gzip member (or several back to back): the header skipped, the deflate stream inflated with Apple's zlib.
    static func gunzip(_ data: Data) throws -> Data {
        var bytes = [UInt8](data)
        var output = Data()
        while bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B {
            let flags = bytes[3]
            var index = 10
            if flags & 0x04 != 0 {
                guard bytes.count >= index + 2 else { break }
                index += 2 + (Int(bytes[index]) | Int(bytes[index + 1]) << 8)
            }
            if flags & 0x08 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
            if flags & 0x10 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
            if flags & 0x02 != 0 { index += 2 }
            guard index < bytes.count else { throw KafkaCodecError(message: "a broken gzip header") }
            let (inflated, used) = try inflate(Array(bytes[index...]))
            output.append(inflated)
            // The member's 8-byte trailer, then maybe another member.
            let next = index + used + 8
            guard next < bytes.count else { break }
            bytes = Array(bytes[next...])
        }
        guard !output.isEmpty || data.isEmpty else { throw KafkaCodecError(message: "not gzip") }
        return output
    }

    /// Raw deflate inflated; how many input bytes it took.
    private static func inflate(_ input: [UInt8]) throws -> (Data, Int) {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw KafkaCodecError(message: "zlib didn't start")
        }
        defer { compression_stream_destroy(stream) }
        let chunk = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        var output = Data()
        return try input.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return (output, 0) }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = source.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(buffer, count: chunk - stream.pointee.dst_size)
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return (output, source.count - stream.pointee.src_size)
                default:
                    throw KafkaCodecError(message: "broken gzip data")
                }
            }
        }
    }

    // MARK: - snappy

    /// Snappy as Kafka's clients write it: xerial's framing (a magic header, then length-prefixed blocks) or,
    /// without the header, a single raw block.
    static func snappy(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        let magic: [UInt8] = [0x82, 0x53, 0x4E, 0x41, 0x50, 0x50, 0x59, 0x00]
        guard bytes.count >= 16, Array(bytes[0..<8]) == magic else { return try snappyBlock(bytes[...]) }
        var index = 16
        var output = Data()
        while index + 4 <= bytes.count {
            let length = Int(bytes[index]) << 24 | Int(bytes[index + 1]) << 16 | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            index += 4
            guard length >= 0, index + length <= bytes.count else { throw KafkaCodecError(message: "a cut snappy block") }
            output.append(try snappyBlock(bytes[index..<index + length]))
            index += length
        }
        return output
    }

    static func snappyBlock(_ input: ArraySlice<UInt8>) throws -> Data {
        var index = input.startIndex
        var length = 0
        var shift = 0
        while true {
            guard index < input.endIndex, shift < 35 else { throw KafkaCodecError(message: "a broken snappy length") }
            let byte = input[index]
            index += 1
            length |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        var output = [UInt8]()
        output.reserveCapacity(length)
        func copy(_ offset: Int, _ count: Int) throws {
            guard offset > 0, offset <= output.count else { throw KafkaCodecError(message: "a broken snappy copy") }
            let start = output.count - offset
            for step in 0..<count { output.append(output[start + step]) }
        }
        while index < input.endIndex {
            let tag = input[index]
            index += 1
            switch tag & 3 {
            case 0:
                var count = Int(tag >> 2)
                if count >= 60 {
                    let extra = count - 59
                    guard index + extra <= input.endIndex else { throw KafkaCodecError(message: "a cut snappy literal") }
                    count = 0
                    for step in 0..<extra { count |= Int(input[index + step]) << (8 * step) }
                    index += extra
                }
                count += 1
                guard index + count <= input.endIndex else { throw KafkaCodecError(message: "a cut snappy literal") }
                output.append(contentsOf: input[index..<index + count])
                index += count
            case 1:
                guard index < input.endIndex else { throw KafkaCodecError(message: "a cut snappy copy") }
                let count = Int((tag >> 2) & 7) + 4
                let offset = Int(tag >> 5) << 8 | Int(input[index])
                index += 1
                try copy(offset, count)
            case 2:
                guard index + 2 <= input.endIndex else { throw KafkaCodecError(message: "a cut snappy copy") }
                let offset = Int(input[index]) | Int(input[index + 1]) << 8
                index += 2
                try copy(offset, Int(tag >> 2) + 1)
            default:
                guard index + 4 <= input.endIndex else { throw KafkaCodecError(message: "a cut snappy copy") }
                let offset = Int(input[index]) | Int(input[index + 1]) << 8 | Int(input[index + 2]) << 16 | Int(input[index + 3]) << 24
                index += 4
                try copy(offset, Int(tag >> 2) + 1)
            }
        }
        guard output.count == length else { throw KafkaCodecError(message: "snappy gave \(output.count) bytes, not \(length)") }
        return Data(output)
    }

    // MARK: - LZ4

    /// An LZ4 frame, as Kafka's clients write it; blocks may refer back to earlier ones, so they're decoded into
    /// one buffer.
    static func lz4Frame(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        var output = [UInt8]()
        var index = 0
        while index + 7 <= bytes.count {
            let magic = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
            if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
                // A skippable frame.
                let size = Int(bytes[index + 4]) | Int(bytes[index + 5]) << 8 | Int(bytes[index + 6]) << 16 | Int(bytes[index + 7]) << 24
                index += 8 + size
                continue
            }
            guard magic == 0x184D_2204 else { throw KafkaCodecError(message: "not an LZ4 frame") }
            let flags = bytes[index + 4]
            index += 6 // magic, FLG, BD
            if flags & 0x08 != 0 { index += 8 } // content size
            if flags & 0x01 != 0 { index += 4 } // dictionary id
            index += 1 // header checksum
            let blockChecksum = flags & 0x10 != 0
            while index + 4 <= bytes.count {
                let word = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
                index += 4
                if word == 0 { break }
                let size = Int(word & 0x7FFF_FFFF)
                guard index + size <= bytes.count else { throw KafkaCodecError(message: "a cut LZ4 block") }
                if word & 0x8000_0000 != 0 {
                    output.append(contentsOf: bytes[index..<index + size])
                } else {
                    try lz4Block(bytes[index..<index + size], into: &output)
                }
                index += size + (blockChecksum ? 4 : 0)
            }
            if flags & 0x04 != 0 { index += 4 } // content checksum
        }
        return Data(output)
    }

    /// An LZ4 block appended to `output`, whose earlier bytes it may copy from.
    static func lz4Block(_ input: ArraySlice<UInt8>, into output: inout [UInt8]) throws {
        var index = input.startIndex
        while index < input.endIndex {
            let token = input[index]
            index += 1
            var literals = Int(token >> 4)
            if literals == 15 {
                while index < input.endIndex {
                    let byte = input[index]
                    index += 1
                    literals += Int(byte)
                    if byte != 255 { break }
                }
            }
            guard index + literals <= input.endIndex else { throw KafkaCodecError(message: "a cut LZ4 literal") }
            output.append(contentsOf: input[index..<index + literals])
            index += literals
            // The last sequence has literals only.
            guard index < input.endIndex else { break }
            guard index + 2 <= input.endIndex else { throw KafkaCodecError(message: "a cut LZ4 match") }
            let offset = Int(input[index]) | Int(input[index + 1]) << 8
            index += 2
            var count = Int(token & 0x0F)
            if count == 15 {
                while index < input.endIndex {
                    let byte = input[index]
                    index += 1
                    count += Int(byte)
                    if byte != 255 { break }
                }
            }
            count += 4
            guard offset > 0, offset <= output.count else { throw KafkaCodecError(message: "a broken LZ4 match") }
            let start = output.count - offset
            for step in 0..<count { output.append(output[start + step]) }
        }
    }
}
