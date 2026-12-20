import Foundation

/// Check the declared adapter kind and, for local weights, the architecture before stopping a healthy server.
/// Tensor shapes are validated by the server when it loads the pair.
public enum GGUFAdapter {
    public static func validate(_ url: URL, model: String) throws {
        guard url.pathExtension.lowercased() == "gguf" else { throw CocoaError(.fileReadCorruptFile) }
        let adapter = try metadata(url, adapter: true)
        guard adapter["general.type"] == "adapter", adapter["adapter.type"] == "lora",
              let architecture = adapter["general.architecture"], !architecture.isEmpty else {
            throw EngineError(String(localized: "The file does not declare a LoRA adapter."))
        }
        let path = (model as NSString).expandingTildeInPath
        if path.hasPrefix("/") || path.hasSuffix(".gguf") {
            let base = try metadata(URL(filePath: path), adapter: false)
            guard architecture == base["general.architecture"] else {
                throw EngineError(String(localized: "The adapter and base model use different architectures."))
            }
        }
    }

    private static func metadata(_ url: URL, adapter: Bool) throws -> [String: String] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var reader = Reader(data: try handle.read(upToCount: 65_536) ?? Data())
        do { return try reader.fields(adapter: adapter) }
        catch {
            guard reader.data.count == 65_536 else { throw error }
            try handle.seek(toOffset: 0)
            var extended = Reader(data: try handle.read(upToCount: 16 * 1024 * 1024) ?? Data())
            return try extended.fields(adapter: adapter)
        }
    }

    struct Reader {
        let data: Data
        var position = 0

        mutating func take(_ size: Int) throws -> Range<Int> {
            guard size >= 0, size <= data.count - position else { throw CocoaError(.fileReadCorruptFile) }
            defer { position += size }
            return position..<(position + size)
        }

        mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let range = try take(MemoryLayout<T>.size)
            return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: range.lowerBound, as: T.self)) }
        }

        mutating func length() throws -> Int {
            guard let count = Int(exactly: try number(UInt64.self)) else { throw CocoaError(.fileReadCorruptFile) }
            return count
        }

        mutating func string() throws -> String {
            let size = try length()
            let range = try take(size)
            guard let text = String(data: data[range], encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            return text
        }

        mutating func skip(_ type: UInt32, count: Int) throws {
            let width: Int
            switch type {
            case 0, 1, 7: width = 1
            case 2, 3: width = 2
            case 4, 5, 6: width = 4
            case 10, 11, 12: width = 8
            case 8:
                for _ in 0..<count {
                    let bytes = try length()
                    _ = try take(bytes)
                }
                return
            default: throw CocoaError(.fileReadCorruptFile)
            }
            guard count <= data.count / width else { throw CocoaError(.fileReadCorruptFile) }
            _ = try take(width * count)
        }

        mutating func fields(adapter: Bool) throws -> [String: String] {
            guard try number(UInt32.self) == 0x46554747, [2, 3].contains(try number(UInt32.self)),
                  try number(UInt64.self) > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let count = try length()
            let keys: Set<String> = adapter ? ["general.architecture", "general.type", "adapter.type"] : ["general.architecture"]
            var values: [String: String] = [:]
            for _ in 0..<count {
                let key = try string()
                let type = try number(UInt32.self)
                if type == 8 && keys.contains(key) {
                    values[key] = try string()
                    if values.count == keys.count { break }
                } else if type == 9 {
                    let element = try number(UInt32.self)
                    let size = try length()
                    try skip(element, count: size)
                } else { try skip(type, count: 1) }
            }
            return values
        }
    }
}
