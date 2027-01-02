import Foundation

/// EFI and Tiano decompression as in EDK2's Decompress.c: an 8-byte header (compressed and original size,
/// little-endian), then blocks of LZ77 codes with Huffman tables. EFI uses 4 bits for the position-set count, Tiano 5.
enum TianoDecoder {
    private static let nc = 510, nt = 19, tbit = 5, cbit = 9, maxNP = 31, npt = 31, threshold = 3

    /// Decoded bytes, nil when the stream is damaged or the original size is above `limit`.
    static func decode(_ data: Data, tiano: Bool, limit: Int) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return nil }
        let compSize = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        let origSize = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
        guard origSize <= limit, compSize <= bytes.count - 8 else { return nil }
        var state = State(bytes: Array(bytes[8..<(8 + compSize)]), pbit: tiano ? 5 : 4)
        var output = [UInt8]()
        output.reserveCapacity(origSize)
        while output.count < origSize {
            guard let c = state.decodeC() else { return nil }
            if c < 256 {
                output.append(UInt8(c))
            } else {
                let length = c - (256 - threshold)
                guard let p = state.decodeP() else { return nil }
                let from = output.count - p - 1
                guard from >= 0 else { return nil }
                for i in 0..<length where output.count < origSize { output.append(output[from + i]) }
            }
        }
        // Reading past the compressed bytes means the stream was cut.
        guard state.position <= 8 * compSize + 32 else { return nil }
        return Data(output)
    }

    private enum Slot { case table(Int), left(Int), right(Int) }

    private struct State {
        let bytes: [UInt8]
        let pbit: Int
        var position = 0
        var blockSize = 0
        var left = [Int](repeating: 0, count: 2 * nc - 1), right = [Int](repeating: 0, count: 2 * nc - 1)
        var cLen = [Int](repeating: 0, count: nc), ptLen = [Int](repeating: 0, count: npt)
        var cTable = [Int](repeating: 0, count: 4096), ptTable = [Int](repeating: 0, count: 256)

        init(bytes: [UInt8], pbit: Int) { self.bytes = bytes; self.pbit = pbit }

        /// The next 32 bits, most significant first, zero past the end.
        var buffer: UInt32 {
            var value: UInt64 = 0
            let first = position >> 3
            for i in 0..<5 { value = value << 8 | UInt64(first + i < bytes.count ? bytes[first + i] : 0) }
            return UInt32(truncatingIfNeeded: value >> (8 - UInt64(position & 7)))
        }

        mutating func bits(_ n: Int) -> Int {
            let value = n == 0 ? 0 : Int(buffer >> UInt32(32 - n))
            position += n
            return value
        }

        mutating func walkTree(_ start: Int, below limit: Int, skip: Int) -> Int {
            var index = start, mask: UInt32 = 1 << UInt32(31 - skip)
            let word = buffer
            while index >= limit {
                guard mask != 0, index < left.count else { return -1 }
                index = word & mask != 0 ? right[index] : left[index]
                mask >>= 1
            }
            return index
        }

        mutating func decodeC() -> Int? {
            if blockSize == 0 {
                blockSize = bits(16)
                guard readPTLen(nt, tbit, special: 3), readCLen(), readPTLen(maxNP, pbit, special: -1) else { return nil }
            }
            blockSize -= 1
            let index = walkTree(cTable[Int(buffer >> 20)], below: nc, skip: 12)
            guard index >= 0 else { return nil }
            position += cLen[index]
            return index
        }

        mutating func decodeP() -> Int? {
            let value = walkTree(ptTable[Int(buffer >> 24)], below: maxNP, skip: 8)
            guard value >= 0 else { return nil }
            position += ptLen[value]
            return value > 1 ? (1 << (value - 1)) + bits(value - 1) : value
        }

        mutating func readPTLen(_ nn: Int, _ nbit: Int, special: Int) -> Bool {
            let number = bits(nbit)
            if number == 0 {
                let c = bits(nbit)
                guard c < nn else { return false }
                for i in 0..<256 { ptTable[i] = c }
                for i in 0..<nn { ptLen[i] = 0 }
                return true
            }
            guard number <= nn else { return false }
            var index = 0
            while index < number && index < npt {
                var c = Int(buffer >> 29)
                if c == 7 {
                    var mask: UInt32 = 1 << 28
                    let word = buffer
                    while mask != 0, word & mask != 0 { mask >>= 1; c += 1 }
                    guard c <= 16 else { return false }
                }
                position += c < 7 ? 3 : c - 3
                ptLen[index] = c; index += 1
                if index == special {
                    var zeros = bits(2)
                    while zeros > 0 && index < npt { ptLen[index] = 0; index += 1; zeros -= 1 }
                }
            }
            while index < nn && index < npt { ptLen[index] = 0; index += 1 }
            return makeTable(nn, ptLen, 8, table: false)
        }

        mutating func readCLen() -> Bool {
            let number = bits(cbit)
            if number == 0 {
                let c = bits(cbit)
                guard c < nc else { return false }
                for i in 0..<nc { cLen[i] = 0 }
                for i in 0..<4096 { cTable[i] = c }
                return true
            }
            guard number <= nc else { return false }
            var index = 0
            while index < number && index < nc {
                let c = walkTree(ptTable[Int(buffer >> 24)], below: nt, skip: 8)
                guard c >= 0 else { return false }
                position += ptLen[c]
                if c <= 2 {
                    var zeros = c == 0 ? 1 : c == 1 ? bits(4) + 3 : bits(cbit) + 20
                    while zeros > 0 && index < nc { cLen[index] = 0; index += 1; zeros -= 1 }
                } else {
                    cLen[index] = c - 2; index += 1
                }
            }
            while index < nc { cLen[index] = 0; index += 1 }
            return makeTable(nc, cLen, 12, table: true)
        }

        /// Canonical Huffman lookup table of `tableBits` bits; longer codes continue in the left/right tree.
        mutating func makeTable(_ count: Int, _ lengths: [Int], _ tableBits: Int, table isC: Bool) -> Bool {
            var counts = [Int](repeating: 0, count: 17)
            for i in 0..<count {
                guard lengths[i] <= 16 else { return false }
                counts[lengths[i]] += 1
            }
            var start = [Int](repeating: 0, count: 18), weight = [Int](repeating: 0, count: 17)
            for i in 1...16 { start[i + 1] = start[i] + (counts[i] << (16 - i)) }
            guard start[17] == 1 << 16 else { return false }
            let ju = 16 - tableBits
            for i in 1...tableBits { start[i] >>= ju; weight[i] = 1 << (tableBits - i) }
            for i in (tableBits + 1)...16 { weight[i] = 1 << (16 - i) }
            let size = 1 << tableBits
            var t = isC ? cTable : ptTable
            var index = start[tableBits + 1] >> ju
            if index != 0 { while index < size { t[index] = 0; index += 1 } }
            var avail = count
            let mask = 1 << (15 - tableBits)
            for char in 0..<count {
                let length = lengths[char]
                guard length > 0 else { continue }
                let next = start[length] + weight[length]
                if length <= tableBits {
                    guard next <= size else { return false }
                    for i in start[length]..<next { t[i] = char }
                } else {
                    var code = start[length]
                    var slot = Slot.table(code >> ju)
                    for _ in 0..<(length - tableBits) {
                        var node: Int
                        switch slot { case .table(let i): node = t[i]; case .left(let i): node = left[i]; case .right(let i): node = right[i] }
                        if node == 0 {
                            guard avail < left.count else { return false }
                            left[avail] = 0; right[avail] = 0; node = avail
                            switch slot { case .table(let i): t[i] = avail; case .left(let i): left[i] = avail; case .right(let i): right[i] = avail }
                            avail += 1
                        }
                        guard node < left.count else { return false }
                        slot = code & mask != 0 ? .right(node) : .left(node)
                        code = (code << 1) & 0xffff
                    }
                    switch slot { case .table(let i): t[i] = char; case .left(let i): left[i] = char; case .right(let i): right[i] = char }
                }
                start[length] = next
            }
            if isC { cTable = t } else { ptTable = t }
            return true
        }
    }
}
