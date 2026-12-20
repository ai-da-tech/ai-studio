import Foundation

/// A planning estimate for a single llama.cpp slot with an F16 key/value cache.
public struct ModelResources: Sendable {
    public let weights: Int64
    public let freeDisk: Int64?
    public let physicalMemory: Int64
    public let trainedContext: Int?
    public let bytesPerToken: Int64?
    public static let contexts = [2048, 4096, 8192, 16384, 32768, 65536, 131072]

    public func cache(_ tokens: Int) -> Int64? {
        guard tokens > 0, let bytesPerToken else { return nil }
        let product = bytesPerToken.multipliedReportingOverflow(by: Int64(tokens))
        return product.overflow ? nil : product.partialValue
    }

    /// Keep a quarter of RAM for macOS, other apps and compute buffers.
    public var suggestedContext: Int? {
        guard let trainedContext else { return nil }
        let available = physicalMemory - physicalMemory / 4 - weights
        return Self.contexts.last { tokens in
            guard tokens <= trainedContext, let size = cache(tokens) else { return false }
            return size <= available
        }
    }

    @concurrent public static func inspect(model: String, adapter: String?) async throws -> Self {
        guard let file = ProfileFiles.localFile(model, cache: LocalEngine.llamaModelsFolder) else {
            throw ProfileFiles.Failure.incomplete
        }
        var files = try ProfileFiles.parts(file)
        if let adapter, !adapter.isEmpty { files.append(URL(filePath: adapter)) }
        var bytes: Int64 = 0
        for url in files {
            try Task.checkCancellation()
            let info = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, let size = info.fileSize, size > 0,
                  Int64(size) <= Int64.max - bytes else { throw ProfileFiles.Failure.incomplete }
            bytes += Int64(size)
        }
        let free = try? file.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var reader = GGUFAdapter.Reader(data: try handle.read(upToCount: 16 << 20) ?? Data())
        let properties = try? reader.resourceFields()
        return Self(weights: bytes, freeDisk: free, physicalMemory: Int64(ProcessInfo.processInfo.physicalMemory),
                    trainedContext: properties?.context, bytesPerToken: properties?.stride)
    }
}

extension GGUFAdapter.Reader {
    mutating func resourceFields() throws -> (context: Int?, stride: Int64?) {
        guard try number(UInt32.self) == 0x46554747, [2,3].contains(try number(UInt32.self)),
              try number(UInt64.self) > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let count = try length()
        guard count <= 100_000 else { throw CocoaError(.fileReadCorruptFile) }
        var architecture = ""
        var numbers: [String: Int] = [:]
        for i in 0..<count {
            if i.isMultiple(of: 64) { try Task.checkCancellation() }
            let key = try string()
            let type = try number(UInt32.self)
            if type == 8 && key == "general.architecture" {
                architecture = try string()
            } else if type == 4 {
                numbers[key] = Int(try number(UInt32.self))
            } else if type == 9 {
                let element = try number(UInt32.self)
                let size = try length()
                try skip(element, count: size)
            } else { try skip(type, count: 1) }
        }
        func field(_ key: String) -> Int? { numbers[architecture + "." + key] }
        let context = field("context_length")
        guard !architecture.isEmpty, let layers = field("block_count"), (1...4096).contains(layers),
              let heads = field("attention.head_count"), (1...65536).contains(heads),
              let kv = field("attention.head_count_kv"), (1...heads).contains(kv) else { return (context, nil) }
        let width = field("embedding_length") ?? 0
        let fallback = width.isMultiple(of: heads) ? width / heads : 0
        let key = field("attention.key_length") ?? fallback
        let value = field("attention.value_length") ?? fallback
        guard (1...65536).contains(key), (1...65536).contains(value) else { return (context, nil) }
        return (context, Int64(layers * kv * (key + value) * 2))
    }
}
