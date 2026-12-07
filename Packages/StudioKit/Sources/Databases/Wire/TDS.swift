import Foundation

/// TDS 7.4, SQL Server's protocol: packets, LOGIN7, SQL batches and the tokens that answer them.
enum TDS {
    static func header(_ type: UInt8, last: Bool, payload: Int, id: UInt8 = 1) -> Data {
        let length = payload + 8
        return Data([type, last ? 0x01 : 0x00, UInt8(length >> 8), UInt8(length & 0xFF), 0, 0, id, 0])
    }

    /// A whole message in one packet, for PRELOGIN.
    static func packet(_ type: UInt8, _ payload: [UInt8]) -> Data {
        header(type, last: true, payload: payload.count) + payload
    }

    static func utf16(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf16.count * 2)
        for unit in text.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        return bytes
    }

    static func string(utf16 bytes: some Collection<UInt8>) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var iterator = bytes.makeIterator()
        while let low = iterator.next(), let high = iterator.next() { units.append(UInt16(low) | UInt16(high) << 8) }
        return String(decoding: units, as: UTF16.self)
    }

    static func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    /// LOGIN7: who signs in, to which database, with the password scrambled as TDS asks.
    static func login(user: String, password: String, database: String, server: String, packetSize: Int) -> [UInt8] {
        let host = ProcessInfo.processInfo.hostName
        let fields: [[UInt8]] = [
            utf16(host), utf16(user), utf16(password).map { ($0 << 4 | $0 >> 4) ^ 0xA5 }, utf16("AI Studio"), utf16(server),
            [], utf16("AI Studio"), [], utf16(database)
        ]
        let fixed = 94
        var variable: [UInt8] = []
        var pointers: [UInt8] = []
        for field in fields {
            pointers += le(UInt16(fixed + variable.count)) + le(UInt16(field.count / 2))
            variable += field
        }
        let end = UInt16(fixed + variable.count)
        var body: [UInt8] = []
        body += le(UInt32(0x7400_0004))                       // TDS 7.4
        body += le(UInt32(packetSize))
        body += le(UInt32(7))                                 // client version
        body += le(UInt32(ProcessInfo.processInfo.processIdentifier))
        body += le(UInt32(0))                                 // connection id
        body += [0xE0, 0x03, 0x00, 0x00]                      // USE DB, init DB fatal, SET LANG; init lang fatal, ODBC
        body += le(Int32(0)) + le(UInt32(0x0409))             // time zone, LCID
        body += pointers.prefix(5 * 4)                        // host, user, password, app, server
        body += pointers[(5 * 4)..<(6 * 4)]                   // extension (unused)
        body += pointers[(6 * 4)...]                          // library, language, database
        body += [0, 0, 0, 0, 0, 0]                            // client id
        body += le(end) + le(UInt16(0))                       // SSPI
        body += le(end) + le(UInt16(0))                       // attached file
        body += le(end) + le(UInt16(0))                       // new password
        body += le(UInt32(0))                                 // long SSPI
        let total = UInt32(fixed + variable.count)
        return le(total) + body + variable
    }
}

struct TDSError: LocalizedError, Sendable {
    let number: Int
    let message: String
    var errorDescription: String? { message }
}

/// One column's type as TDS describes it, enough to read its values and name it.
struct TDSType: Sendable {
    var code: UInt8
    var length = 0
    var precision: UInt8 = 0
    var scale: UInt8 = 0
    var encoding: String.Encoding = .windowsCP1252
    var plp = false
    var userType: UInt32 = 0
    var udtName = ""

    /// Fixed lengths of the types that have no length of their own.
    static let fixed: [UInt8: Int] = [0x1F: 0, 0x30: 1, 0x32: 1, 0x34: 2, 0x38: 4, 0x3A: 4, 0x3B: 4, 0x3C: 8, 0x3D: 8, 0x3E: 8, 0x7A: 4, 0x7F: 8]

    var name: String {
        func sized(_ base: String, _ chars: Int) -> String { plp ? "\(base)(max)" : "\(base)(\(chars))" }
        switch code {
        case 0x1F: return "null"
        case 0x30: return "tinyint"
        case 0x32, 0x68: return "bit"
        case 0x34: return "smallint"
        case 0x38: return "int"
        case 0x7F: return "bigint"
        case 0x26: return [1: "tinyint", 2: "smallint", 4: "int", 8: "bigint"][length] ?? "int"
        case 0x3B: return "real"
        case 0x3E: return "float"
        case 0x6D: return length == 4 ? "real" : "float"
        case 0x3C: return "money"
        case 0x7A: return "smallmoney"
        case 0x6E: return length == 4 ? "smallmoney" : "money"
        case 0x3D: return "datetime"
        case 0x3A: return "smalldatetime"
        case 0x6F: return length == 4 ? "smalldatetime" : "datetime"
        case 0x28: return "date"
        case 0x29: return "time(\(scale))"
        case 0x2A: return "datetime2(\(scale))"
        case 0x2B: return "datetimeoffset(\(scale))"
        case 0x37, 0x6A: return "decimal(\(precision), \(scale))"
        case 0x3F, 0x6C: return "numeric(\(precision), \(scale))"
        case 0x24: return "uniqueidentifier"
        case 0x27, 0xA7: return sized("varchar", length)
        case 0x2F, 0xAF: return "char(\(length))"
        case 0xE7: return sized("nvarchar", length / 2)
        case 0xEF: return "nchar(\(length / 2))"
        case 0x25, 0xA5: return sized("varbinary", length)
        case 0x2D, 0xAD: return userType == 80 ? "timestamp" : "binary(\(length))"
        case 0x23: return "text"
        case 0x63: return "ntext"
        case 0x22: return "image"
        case 0x62: return "sql_variant"
        case 0xF1: return "xml"
        case 0xF0: return udtName
        default: return String(format: "type 0x%02X", code)
        }
    }

    var isText: Bool { [0x27, 0x2F, 0xA7, 0xAF, 0x23].contains(code) }
    var isUnicode: Bool { [0xE7, 0xEF, 0x63, 0xF1].contains(code) }
    var isLong: Bool { [0x22, 0x23, 0x63].contains(code) }

    /// The code page of a collation: UTF-8 when it says so, else by its SQL sort or Windows locale.
    static func encoding(collation: [UInt8]) -> String.Encoding {
        guard collation.count == 5 else { return .windowsCP1252 }
        let info = UInt32(collation[0]) | UInt32(collation[1]) << 8 | UInt32(collation[2]) << 16 | UInt32(collation[3]) << 24
        if (info >> 20) & 0x40 != 0 { return .utf8 }
        let sort = collation[4]
        let codePage: UInt32
        switch sort {
        case 0: codePage = Self.codePage(lcid: info & 0xFFFFF)
        case 30...34: codePage = 437
        case 51...54, 71...75, 183...186: codePage = 1252
        case 40...61: codePage = 850
        case 80...96: codePage = 1250
        case 104...108: codePage = 1251
        case 112...124: codePage = 1253
        case 128...130: codePage = 1254
        case 136...138: codePage = 1255
        case 144...146: codePage = 1256
        case 152...160: codePage = 1257
        case 192...200: codePage = 932
        default: codePage = 1252
        }
        let encoding = CFStringConvertWindowsCodepageToEncoding(codePage)
        guard encoding != kCFStringEncodingInvalidId else { return .windowsCP1252 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
    }

    static func codePage(lcid: UInt32) -> UInt32 {
        switch lcid & 0x3FF {
        case 0x19, 0x22, 0x23, 0x02, 0x2F, 0x3F, 0x44, 0x40, 0x50: 1251
        case 0x05, 0x0E, 0x15, 0x18, 0x1B, 0x24, 0x1C, 0x1A: 1250
        case 0x08: 1253
        case 0x1F, 0x2C, 0x43: 1254
        case 0x0D: 1255
        case 0x01, 0x20, 0x29: 1256
        case 0x25, 0x26, 0x27: 1257
        case 0x2A: 1258
        case 0x1E: 874
        case 0x11: 932
        case 0x12: 949
        case 0x04: [0x0404, 0x0C04, 0x1404].contains(lcid) ? 950 : 936
        default: 1252
        }
    }
}

/// Values as SQL Server Management Studio writes them.
enum TDSValue {
    static func int<T: FixedWidthInteger>(_ bytes: ArraySlice<UInt8>, as type: T.Type) -> T {
        var value: T = 0
        for (index, byte) in bytes.prefix(MemoryLayout<T>.size).enumerated() { value |= T(truncatingIfNeeded: byte) << (index * 8) }
        return value
    }

    static func format(_ type: TDSType, _ bytes: [UInt8]) -> String {
        let all = bytes[...]
        switch type.code {
        case 0x30: return String(bytes.first ?? 0)
        case 0x32, 0x68: return bytes.first == 0 ? "false" : "true"
        case 0x34: return String(int(all, as: Int16.self))
        case 0x38: return String(int(all, as: Int32.self))
        case 0x7F: return String(int(all, as: Int64.self))
        case 0x26:
            switch bytes.count {
            case 1: return String(bytes[0])
            case 2: return String(int(all, as: Int16.self))
            case 4: return String(int(all, as: Int32.self))
            default: return String(int(all, as: Int64.self))
            }
        case 0x3B, 0x3E, 0x6D:
            if bytes.count == 4 { return "\(Float(bitPattern: int(all, as: UInt32.self)))" }
            return JSNumber.format(Double(bitPattern: int(all, as: UInt64.self)))
        case 0x3C, 0x7A, 0x6E:
            let units = bytes.count == 4
                ? Int64(int(all, as: Int32.self))
                : Int64(int(all.prefix(4), as: Int32.self)) << 32 | Int64(int(all.dropFirst(4), as: UInt32.self))
            return decimal(magnitude: UInt128(units.magnitude), negative: units < 0, scale: 4)
        case 0x37, 0x3F, 0x6A, 0x6C:
            guard let sign = bytes.first else { return "" }
            return decimal(magnitude: int(all.dropFirst(), as: UInt128.self), negative: sign == 0, scale: Int(type.scale))
        case 0x3D, 0x3A, 0x6F:
            if bytes.count == 4 {
                let days = Int(int(all, as: UInt16.self)), minutes = Int(int(all.dropFirst(2), as: UInt16.self))
                return date(daysSince1: days + 693_595) + " " + clock(Int64(minutes) * 60, scale: 0)
            }
            let days = Int(int(all, as: Int32.self)), ticks = Int64(int(all.dropFirst(4), as: UInt32.self))
            let milliseconds = (ticks * 10 + 1) / 3
            return date(daysSince1: days + 693_595) + " " + clock(milliseconds, scale: 3)
        case 0x28:
            return date(daysSince1: Int(int(all, as: UInt32.self) & 0xFF_FFFF))
        case 0x29:
            return clock(Int64(int(all, as: UInt64.self)), scale: Int(type.scale))
        case 0x2A, 0x2B:
            let timeLength = bytes.count - (type.code == 0x2A ? 3 : 5)
            guard timeLength > 0 else { return "" }
            let scale = Int(type.scale)
            let perDay = 86_400 * pow10(scale)
            var units = Int64(int(all.prefix(timeLength), as: UInt64.self))
            var days = Int(int(all.dropFirst(timeLength).prefix(3), as: UInt32.self) & 0xFF_FFFF)
            var suffix = ""
            if type.code == 0x2B {
                let offset = Int(int(all.dropFirst(timeLength + 3), as: Int16.self))
                units += Int64(offset) * 60 * pow10(scale)
                while units < 0 { units += perDay; days -= 1 }
                while units >= perDay { units -= perDay; days += 1 }
                suffix = String(format: " %@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 60, abs(offset) % 60)
            }
            return date(daysSince1: days) + " " + clock(units, scale: scale) + suffix
        case 0x24:
            guard bytes.count == 16 else { return SQLText.hex(Data(bytes)) }
            let order = [3, 2, 1, 0, -1, 5, 4, -1, 7, 6, -1, 8, 9, -1, 10, 11, 12, 13, 14, 15]
            return order.map { $0 < 0 ? "-" : String(format: "%02X", bytes[$0]) }.joined()
        case _ where type.isUnicode:
            return TDS.string(utf16: bytes)
        case _ where type.isText:
            return String(bytes: bytes, encoding: type.encoding) ?? String(decoding: bytes, as: UTF8.self)
        default:
            return SQLText.hex(Data(bytes))
        }
    }

    static func pow10(_ n: Int) -> Int64 {
        (0..<n).reduce(1) { value, _ in value * 10 }
    }

    static func decimal(magnitude: UInt128, negative: Bool, scale: Int) -> String {
        var digits = String(magnitude)
        if scale > 0 {
            if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
            digits.insert(".", at: digits.index(digits.endIndex, offsetBy: -scale))
        }
        return (negative && magnitude != 0 ? "-" : "") + digits
    }

    /// `yyyy-MM-dd` of the day so many days after 0001-01-01, in the proleptic Gregorian calendar.
    static func date(daysSince1: Int) -> String {
        // Howard Hinnant's civil_from_days, from 1970-01-01.
        let z = daysSince1 - 719_162 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// `HH:mm:ss` and `scale` digits of a second, from units of 10^-scale seconds.
    static func clock(_ units: Int64, scale: Int) -> String {
        let per = pow10(scale)
        let seconds = units / per
        var text = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        if scale > 0 {
            let fraction = String(units % per)
            text += "." + String(repeating: "0", count: scale - fraction.count) + fraction
        }
        return text
    }
}
