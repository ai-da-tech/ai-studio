import Foundation

/// A message read from a partition.
public struct KafkaRecord: Identifiable, Sendable, Hashable {
    public var id: String { "\(partition):\(offset)" }
    public let partition: Int32
    public let offset: Int64
    public let timestamp: Date
    public let key: Data?
    public let value: Data?
    public let headers: [KafkaHeader]
    public let compression: KafkaCompression
}

public struct KafkaHeader: Sendable, Hashable {
    public let key: String
    public let value: Data?

    public init(key: String, value: Data?) {
        self.key = key
        self.value = value
    }
}

/// What a partition's record batches held: the records, and batches that couldn't be read (zstd), by offset.
struct KafkaRecordSet {
    var records: [KafkaRecord] = []
    /// The first offset of each batch left unread, and why.
    var unread: [(offset: Int64, count: Int, reason: String)] = []
    /// Where the next fetch starts: past the last batch seen, read or not.
    var next: Int64?
}

enum KafkaRecordBatch {
    /// Record batches (magic 2) of one partition, as Fetch returns them; a batch cut at the end is left for the next
    /// fetch, control batches (transaction markers) are skipped.
    static func decode(_ data: Data, partition: Int32) throws -> KafkaRecordSet {
        var set = KafkaRecordSet()
        var reader = KafkaReader(data)
        while reader.remaining >= 61 {
            let baseOffset = try reader.int64()
            let length = Int(try reader.int32())
            guard length >= 49, reader.remaining >= length else { break }
            var batch = KafkaReader(try reader.take(length))
            _ = try batch.int32() // partition leader epoch
            let magic = try batch.int8()
            guard magic == 2 else {
                set.unread.append((baseOffset, 0, "an old message format (v\(magic))"))
                set.next = baseOffset + 1
                continue
            }
            _ = try batch.uint32() // crc
            let attributes = try batch.int16()
            let lastOffsetDelta = try batch.int32()
            let baseTimestamp = try batch.int64()
            _ = try batch.int64() // max timestamp
            _ = try batch.int64() // producer id
            _ = try batch.int16() // producer epoch
            _ = try batch.int32() // base sequence
            let count = Int(try batch.int32())
            set.next = baseOffset + Int64(lastOffsetDelta) + 1
            if attributes & 0x20 != 0 { continue } // a control batch
            let compression = KafkaCompression(rawValue: Int(attributes & 0x07)) ?? .none
            let body = try batch.take(batch.remaining)
            let plain: Data
            do {
                plain = try KafkaCodecs.decompress(body, compression)
            } catch {
                set.unread.append((baseOffset, count, compression == .zstd ? "zstd" : error.localizedDescription))
                continue
            }
            var records = KafkaReader(plain)
            for _ in 0..<count {
                let size = Int(try records.varint())
                var record = KafkaReader(try records.take(size))
                _ = try record.int8() // attributes
                let timestampDelta = try record.varint()
                let offsetDelta = try record.varint()
                let key = try record.varBytes()
                let value = try record.varBytes()
                let headerCount = Int(try record.varint())
                var headers: [KafkaHeader] = []
                for _ in 0..<max(headerCount, 0) {
                    let name = String(decoding: try record.varBytes() ?? Data(), as: UTF8.self)
                    headers.append(KafkaHeader(key: name, value: try record.varBytes()))
                }
                set.records.append(KafkaRecord(
                    partition: partition, offset: baseOffset + offsetDelta,
                    timestamp: Date(timeIntervalSince1970: Double(baseTimestamp + timestampDelta) / 1000),
                    key: key, value: value, headers: headers, compression: compression
                ))
            }
        }
        return set
    }

    /// One uncompressed batch of one record, for Produce.
    static func encode(key: Data?, value: Data?, headers: [KafkaHeader], timestamp: Date) -> Data {
        let millis = Int64(timestamp.timeIntervalSince1970 * 1000)
        var record = KafkaWriter()
        record.int8(0)
        record.varint(0) // timestamp delta
        record.varint(0) // offset delta
        record.varBytes(key)
        record.varBytes(value)
        record.varint(Int64(headers.count))
        for header in headers {
            record.varBytes(Data(header.key.utf8))
            record.varBytes(header.value)
        }
        var records = KafkaWriter()
        records.varint(Int64(record.data.count))
        records.raw(record.data)

        // From attributes on, what the CRC covers.
        var checked = KafkaWriter()
        checked.int16(0) // attributes: no compression
        checked.int32(0) // last offset delta
        checked.int64(millis)
        checked.int64(millis)
        checked.int64(-1) // producer id
        checked.int16(-1) // producer epoch
        checked.int32(-1) // base sequence
        checked.int32(1)
        checked.raw(records.data)

        var batch = KafkaWriter()
        batch.int64(0)
        batch.int32(Int32(4 + 1 + 4 + checked.data.count))
        batch.int32(-1) // partition leader epoch
        batch.int8(2)
        batch.uint32(CRC32C.checksum(checked.data))
        batch.raw(checked.data)
        return batch.data
    }
}
