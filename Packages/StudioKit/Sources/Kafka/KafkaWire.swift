import Foundation

/// Kafka's wire format, written: big-endian integers, int16-prefixed strings, int32-prefixed bytes and arrays,
/// and the zigzag varints of records.
struct KafkaWriter {
    private(set) var data = Data()

    mutating func int8(_ value: Int8) { data.append(UInt8(bitPattern: value)) }
    mutating func bool(_ value: Bool) { data.append(value ? 1 : 0) }
    mutating func int16(_ value: Int16) { append(UInt16(bitPattern: value).bigEndian) }
    mutating func int32(_ value: Int32) { append(UInt32(bitPattern: value).bigEndian) }
    mutating func uint32(_ value: UInt32) { append(value.bigEndian) }
    mutating func int64(_ value: Int64) { append(UInt64(bitPattern: value).bigEndian) }

    mutating func string(_ value: String) {
        let bytes = Data(value.utf8)
        int16(Int16(bytes.count))
        data.append(bytes)
    }

    mutating func nullableString(_ value: String?) {
        guard let value else { int16(-1); return }
        string(value)
    }

    mutating func bytes(_ value: Data?) {
        guard let value else { int32(-1); return }
        int32(Int32(value.count))
        data.append(value)
    }

    mutating func raw(_ value: Data) { data.append(value) }

    mutating func array<T>(_ items: [T], _ write: (inout KafkaWriter, T) -> Void) {
        int32(Int32(items.count))
        for item in items { write(&self, item) }
    }

    mutating func nullArray() { int32(-1) }

    /// Zigzag varint, as records use.
    mutating func varint(_ value: Int64) {
        var zigzag = UInt64(bitPattern: (value << 1) ^ (value >> 63))
        while zigzag >= 0x80 {
            data.append(UInt8(zigzag & 0x7F) | 0x80)
            zigzag >>= 7
        }
        data.append(UInt8(zigzag))
    }

    mutating func varBytes(_ value: Data?) {
        guard let value else { varint(-1); return }
        varint(Int64(value.count))
        data.append(value)
    }

    private mutating func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }
}

struct KafkaWireError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    static let short = KafkaWireError(message: "Kafka's answer ended early.")
}

/// Kafka's wire format, read.
struct KafkaReader {
    let data: Data
    private(set) var offset: Int

    init(_ data: Data) {
        // Indexes from zero, whatever slice came in.
        self.data = Data(data)
        offset = 0
    }

    var remaining: Int { data.count - offset }
    var isAtEnd: Bool { offset >= data.count }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw KafkaWireError.short }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw KafkaWireError.short }
        var value: T = 0
        for index in 0..<size { value = value << 8 | T(data[offset + index]) }
        offset += size
        return value
    }

    mutating func int8() throws -> Int8 { Int8(bitPattern: try integer(UInt8.self)) }
    mutating func bool() throws -> Bool { try integer(UInt8.self) != 0 }
    mutating func int16() throws -> Int16 { Int16(bitPattern: try integer(UInt16.self)) }
    mutating func int32() throws -> Int32 { Int32(bitPattern: try integer(UInt32.self)) }
    mutating func uint32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func int64() throws -> Int64 { Int64(bitPattern: try integer(UInt64.self)) }

    mutating func string() throws -> String { try nullableString() ?? "" }

    mutating func nullableString() throws -> String? {
        let length = Int(try int16())
        guard length >= 0 else { return nil }
        return String(decoding: try take(length), as: UTF8.self)
    }

    mutating func bytes() throws -> Data? {
        let length = Int(try int32())
        guard length >= 0 else { return nil }
        return try take(length)
    }

    mutating func array<T>(_ read: (inout KafkaReader) throws -> T) throws -> [T] {
        let count = Int(try int32())
        guard count > 0 else { return [] }
        guard count <= remaining else { throw KafkaWireError.short }
        var items: [T] = []
        items.reserveCapacity(count)
        for _ in 0..<count { items.append(try read(&self)) }
        return items
    }

    mutating func varint() throws -> Int64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard remaining > 0, shift < 64 else { throw KafkaWireError.short }
            let byte = data[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        return Int64(bitPattern: result >> 1) ^ -Int64(bitPattern: result & 1)
    }

    mutating func varBytes() throws -> Data? {
        let length = Int(try varint())
        guard length >= 0 else { return nil }
        return try take(length)
    }
}

/// CRC-32C (Castagnoli), the checksum of record batches.
enum CRC32C {
    private static let table: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index)
        for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1 }
        return crc
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Kafka's default partitioner: murmur2 of the key, as the Java client hashes it.
enum Murmur2 {
    static func hash(_ data: Data) -> Int32 {
        let seed: UInt32 = 0x9747_B28C
        let m: UInt32 = 0x5BD1_E995
        let bytes = [UInt8](data)
        let length = bytes.count
        var h = seed ^ UInt32(truncatingIfNeeded: length)
        let blocks = length / 4
        for block in 0..<blocks {
            let i = block * 4
            var k = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
            k = k &* m
            k ^= k >> 24
            k = k &* m
            h = h &* m
            h ^= k
        }
        let tail = blocks * 4
        switch length % 4 {
        case 3:
            h ^= UInt32(bytes[tail + 2]) << 16
            h ^= UInt32(bytes[tail + 1]) << 8
            h ^= UInt32(bytes[tail])
            h = h &* m
        case 2:
            h ^= UInt32(bytes[tail + 1]) << 8
            h ^= UInt32(bytes[tail])
            h = h &* m
        case 1:
            h ^= UInt32(bytes[tail])
            h = h &* m
        default: break
        }
        h ^= h >> 13
        h = h &* m
        h ^= h >> 15
        return Int32(bitPattern: h)
    }

    /// The partition the Java client picks for a key.
    static func partition(for key: Data, count: Int) -> Int32 {
        Int32((Int(hash(key)) & 0x7FFF_FFFF) % max(count, 1))
    }
}
