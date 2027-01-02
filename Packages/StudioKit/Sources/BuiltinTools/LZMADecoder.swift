import Foundation

/// Decoder for the LZMA "alone" layout used by EDK2 GUID-defined sections: five property bytes,
/// an eight-byte little-endian uncompressed size, then the range-coded stream. Output is capped;
/// nil means corrupt input, an unknown size or more than `limit` bytes.
enum LZMADecoder {
    static func decode(_ input: Data, limit: Int) -> Data? {
        let bytes = [UInt8](input)
        guard bytes.count >= 13 else { return nil }
        var props = Int(bytes[0])
        guard props < 9 * 5 * 5 else { return nil }
        let lc = props % 9; props /= 9
        let lp = props % 5, pb = props / 5
        var size: UInt64 = 0
        for index in 0..<8 { size |= UInt64(bytes[5 + index]) << (8 * UInt64(index)) }
        guard size <= UInt64(limit) else { return nil }
        let outSize = Int(size)

        // Range decoder.
        var position = 13, range: UInt32 = 0xffff_ffff, code: UInt32 = 0, failed = false
        func byte() -> UInt32 {
            guard position < bytes.count else { failed = true; return 0 }
            defer { position += 1 }
            return UInt32(bytes[position])
        }
        guard byte() == 0 else { return nil }
        for _ in 0..<4 { code = code << 8 | byte() }
        func normalize() { if range < 1 << 24 { range <<= 8; code = code << 8 | byte() } }
        func bit(_ probs: inout [UInt16], _ index: Int) -> Int {
            let bound = (range >> 11) * UInt32(probs[index])
            if code < bound {
                range = bound; probs[index] += (2048 - probs[index]) >> 5; normalize(); return 0
            }
            range -= bound; code -= bound; probs[index] -= probs[index] >> 5; normalize(); return 1
        }
        func direct(_ count: Int) -> Int {
            var result = 0
            for _ in 0..<count {
                range >>= 1
                let taken: UInt32 = code >= range ? 1 : 0
                code -= range & (0 &- taken)
                result = result << 1 | Int(taken)
                normalize()
            }
            return result
        }
        func tree(_ probs: inout [UInt16], _ base: Int, _ bits: Int) -> Int {
            var m = 1
            for _ in 0..<bits { m = m << 1 | bit(&probs, base + m) }
            return m - (1 << bits)
        }
        func reverseTree(_ probs: inout [UInt16], _ base: Int, _ bits: Int) -> Int {
            var m = 1, symbol = 0
            for index in 0..<bits { let b = bit(&probs, base + m); m = m << 1 | b; symbol |= b << index }
            return symbol
        }

        let fresh: UInt16 = 1024
        var literal = [UInt16](repeating: fresh, count: 0x300 << (lc + lp))
        var isMatch = [UInt16](repeating: fresh, count: 12 << 4), isRep = [UInt16](repeating: fresh, count: 12)
        var isRepG0 = [UInt16](repeating: fresh, count: 12), isRepG1 = [UInt16](repeating: fresh, count: 12)
        var isRepG2 = [UInt16](repeating: fresh, count: 12), isRep0Long = [UInt16](repeating: fresh, count: 12 << 4)
        var slot = [UInt16](repeating: fresh, count: 4 << 6), special = [UInt16](repeating: fresh, count: 115)
        var align = [UInt16](repeating: fresh, count: 16)
        // Length coder: choice, choice2, low[16][8], mid[16][8], high[256].
        var lengths = [[UInt16]](repeating: [UInt16](repeating: fresh, count: 2 + 256 + 256 + 256), count: 2)
        func length(_ which: Int, _ posState: Int) -> Int {
            if bit(&lengths[which], 0) == 0 { return tree(&lengths[which], 2 + posState * 8, 3) }
            if bit(&lengths[which], 1) == 0 { return 8 + tree(&lengths[which], 2 + 128 + posState * 8, 3) }
            return 16 + tree(&lengths[which], 2 + 256, 8)
        }

        var out = [UInt8](), reps = [0, 0, 0, 0], state = 0
        out.reserveCapacity(outSize)
        while out.count < outSize {
            if failed { return nil }
            let posState = out.count & ((1 << pb) - 1)
            if bit(&isMatch, state << 4 + posState) == 0 {
                let previous = out.last.map(Int.init) ?? 0
                let base = 0x300 * (((out.count & ((1 << lp) - 1)) << lc) + (previous >> (8 - lc)))
                var symbol = 1
                if state >= 7, reps[0] < out.count {
                    var matchByte = Int(out[out.count - reps[0] - 1])
                    while symbol < 0x100 {
                        let matchBit = (matchByte >> 7) & 1; matchByte <<= 1
                        let b = bit(&literal, base + ((1 + matchBit) << 8) + symbol)
                        symbol = symbol << 1 | b
                        if matchBit != b { break }
                    }
                }
                while symbol < 0x100 { symbol = symbol << 1 | bit(&literal, base + symbol) }
                out.append(UInt8(symbol & 0xff))
                state = state < 4 ? 0 : state < 10 ? state - 3 : state - 6
                continue
            }
            var count: Int
            if bit(&isRep, state) == 1 {
                guard !out.isEmpty else { return nil }
                if bit(&isRepG0, state) == 0 {
                    if bit(&isRep0Long, state << 4 + posState) == 0 {
                        state = state < 7 ? 9 : 11
                        guard reps[0] < out.count else { return nil }
                        out.append(out[out.count - reps[0] - 1])
                        continue
                    }
                } else {
                    let distance: Int
                    if bit(&isRepG1, state) == 0 { distance = reps[1] }
                    else {
                        if bit(&isRepG2, state) == 0 { distance = reps[2] } else { distance = reps[3]; reps[3] = reps[2] }
                        reps[2] = reps[1]
                    }
                    reps[1] = reps[0]; reps[0] = distance
                }
                count = length(1, posState)
                state = state < 7 ? 8 : 11
            } else {
                reps[3] = reps[2]; reps[2] = reps[1]; reps[1] = reps[0]
                count = length(0, posState)
                state = state < 7 ? 7 : 10
                let slotValue = tree(&slot, min(count, 3) << 6, 6)
                if slotValue < 4 { reps[0] = slotValue } else {
                    let directBits = (slotValue >> 1) - 1
                    var distance = (2 | (slotValue & 1)) << directBits
                    if slotValue < 14 {
                        distance += reverseTree(&special, distance - slotValue, directBits)
                    } else {
                        distance += direct(directBits - 4) << 4
                        distance += reverseTree(&align, 0, 4)
                    }
                    if distance == 0xffff_ffff { break }  // end marker
                    reps[0] = distance
                }
            }
            count += 2
            guard reps[0] < out.count else { return nil }
            for _ in 0..<min(count, outSize - out.count) { out.append(out[out.count - reps[0] - 1]) }
        }
        return failed || out.count != outSize ? nil : Data(out)
    }
}

extension LZMADecoder {
    /// Reverses the x86 BCJ filter (LZMA SDK x86_Convert, decoding, ip 0) that EDK2's LZMAF86 sections apply before LZMA.
    static func x86Decode(_ input: Data) -> Data {
        var data = [UInt8](input)
        guard data.count >= 5 else { return input }
        let allowed: [Bool] = [true, true, true, false, true, false, false, false]
        let bitNumber = [0, 1, 2, 2, 3, 3, 3, 3]
        func msByte(_ b: UInt8) -> Bool { b == 0 || b == 0xFF }
        var position = 0, previous = -1, mask = 0
        let limit = data.count - 4
        while true {
            while position < limit, data[position] & 0xFE != 0xE8 { position += 1 }
            if position >= limit { break }
            let distance = position - previous
            if distance > 3 { mask = 0 } else {
                mask = (mask << (distance - 1)) & 7
                if mask != 0, !allowed[mask] || msByte(data[position + 4 - bitNumber[mask]]) {
                    previous = position; mask = ((mask << 1) & 7) | 1; position += 1
                    continue
                }
            }
            previous = position
            if msByte(data[position + 4]) {
                var source = UInt32(data[position + 4]) << 24 | UInt32(data[position + 3]) << 16
                    | UInt32(data[position + 2]) << 8 | UInt32(data[position + 1])
                var target: UInt32
                while true {
                    target = source &- UInt32(truncatingIfNeeded: position + 5)
                    if mask == 0 { break }
                    let index = bitNumber[mask] * 8
                    if !msByte(UInt8(truncatingIfNeeded: target >> UInt32(24 - index))) { break }
                    source = target ^ (UInt32(1) << UInt32(32 - index) &- 1)
                }
                data[position + 4] = (target >> 24) & 1 == 0 ? 0 : 0xFF
                data[position + 3] = UInt8(truncatingIfNeeded: target >> 16)
                data[position + 2] = UInt8(truncatingIfNeeded: target >> 8)
                data[position + 1] = UInt8(truncatingIfNeeded: target)
                position += 5
            } else {
                mask = ((mask << 1) & 7) | 1; position += 1
            }
        }
        return Data(data)
    }
}
