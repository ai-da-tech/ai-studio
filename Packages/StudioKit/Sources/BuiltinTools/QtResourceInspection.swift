import CryptoKit
import Foundation

/// Read standalone and embedded RCC trees. Resource names and locales are display metadata only.
enum QtResourceInspection {
    static var zstdExecutable: String? {
        ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    enum Decoder: Sendable {
        case zlib
        case zstd

        func decode(_ data: Data) async throws -> Data {
            switch self {
            case .zlib:
                return try inflateResource(data)
            case .zstd:
                guard let executable = zstdExecutable else { throw CocoaError(.fileReadUnsupportedScheme) }
                guard data.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) else { throw CocoaError(.fileReadCorruptFile) }
                // Suppress diagnostics and live text forwarding for binary output.
                let result = try await ProcessRunner.$liveOutput.withValue(nil) {
                    try await ProcessRunner.run(executable, ["-qqdc", "--memory=64MB"],
                                                timeout: .seconds(15), limit: 64 * 1024 * 1024,
                                                input: data, retainData: true)
                }
                guard !result.timedOut, result.status == 0 else { throw CocoaError(.fileReadCorruptFile) }
                guard let output = result.completeData else { throw CocoaError(.fileReadTooLarge) }
                return output
            }
        }
    }

    // qCompress stores a big-endian size followed by a complete zlib stream.
    static func inflateResource(_ data: Data) throws -> Data {
        guard data.count >= 4 else { throw CocoaError(.fileReadCorruptFile) }
        let size = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard size <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        if size == 0, data.count == 4 { return Data() }
        return try ArtifactZlib.decode(data.dropFirst(4), size: size)
    }

    private static let limit = 64 * 1024 * 1024

    static func inspect(_ file: FileHandle, source: URL) throws -> ArtifactInspection {
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        var budget = limit
        return try parse(data, source: source, embedded: false, budget: &budget)
    }

    /// Keep the slice indices in host-file coordinates for export and digest verification.
    static func embedded(_ file: FileHandle, source: URL) throws -> ArtifactInspection? {
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: limit) else { return nil }
        let magic = Data("qres".utf8)
        var cursor = 0, budget = limit
        for _ in 0..<32 {
            try Task.checkCancellation()
            guard let match = data.range(of: magic, in: cursor..<data.endIndex) else { break }
            cursor = match.upperBound
            do {
                return try parse(data[match.lowerBound...], source: source, embedded: true, budget: &budget)
            } catch is CocoaError {
                // A constant in program code can contain the magic without a resource tree.
                continue
            }
        }
        return nil
    }

    private static func parse(_ data: Data, source: URL, embedded: Bool, budget: inout Int) throws -> ArtifactInspection {
        let invalid = CocoaError(.fileReadCorruptFile)
        let origin = data.startIndex
        func number(_ offset: Int, _ width: Int = 4) throws -> Int {
            guard offset >= origin, offset + width <= data.endIndex else { throw invalid }
            return data[offset..<(offset + width)].reduce(0) { ($0 << 8) | Int($1) }
        }
        guard data.starts(with: "qres".utf8) else { throw invalid }
        let version = try number(origin + 4)
        guard (1...3).contains(version) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let tree = origin + (try number(origin + 8))
        let payloads = origin + (try number(origin + 12))
        let names = origin + (try number(origin + 16))
        let flags = version == 3 ? try number(origin + 20) : 0
        let headerSize = version == 3 ? 24 : 20
        let stride = version == 1 ? 14 : 22
        guard origin + headerSize <= payloads, payloads <= names, names <= tree, tree + stride <= data.endIndex else {
            throw invalid
        }
        let available = (data.endIndex - tree) / stride
        let nodeCount = embedded ? min(available, 5000) : available
        guard nodeCount <= 5000 else { throw CocoaError(.fileReadTooLarge) }
        var pending = [(index: 0, parent: ":")]
        var seen: Set<Int> = [0]
        var rows = [String](), regions = [GPUAssetRegion]()
        let canDecodeZstd = zstdExecutable != nil
        var partial = flags & ~5 != 0
        while let node = pending.popLast() {
            try Task.checkCancellation()
            let offset = tree + node.index * stride
            let attributes = try number(offset + 4, 2)
            var path = node.parent
            if node.index != 0 {
                let name = names + (try number(offset))
                guard name + 6 <= tree else { throw invalid }
                let length = try number(name, 2) * 2
                guard length > 0, length <= 8192, name + 6 + length <= tree,
                      let component = String(data: data[(name + 6)..<(name + 6 + length)], encoding: .utf16BigEndian),
                      !component.contains("/"), !component.contains("\0") else { throw invalid }
                path += "/" + component
                guard path.utf8.count <= 4096 else { throw CocoaError(.fileReadTooLarge) }
            }
            if attributes & 2 != 0 {
                let count = try number(offset + 6), first = try number(offset + 10)
                guard first <= nodeCount, count <= nodeCount - first else { throw invalid }
                for child in (first..<(first + count)).reversed() {
                    guard seen.insert(child).inserted else { throw invalid }
                    pending.append((child, path))
                }
                continue
            }
            guard node.index != 0 else { throw invalid }
            let territory = try number(offset + 6, 2), language = try number(offset + 8, 2)
            let start = payloads + (try number(offset + 10))
            guard start + 4 <= names else { throw invalid }
            let length = try number(start)
            guard length <= names - start - 4 else { throw invalid }
            let compression = [0: "none", 1: "zlib", 4: "zstd"][attributes] ?? "unknown"
            if compression == "unknown" { partial = true }
            let label = "\(path.debugDescription) language=\(language) territory=\(territory) compression=\(compression) bytes=\(length)"
            guard length <= budget else {
                rows.append(label + " sha256=skipped(byteLimit)")
                partial = true
                continue
            }
            budget -= length
            let digest = SHA256.hash(data: data[(start + 4)..<(start + 4 + length)])
            rows.append(label + " sha256=" + digest.map { String(format: "%02x", $0) }.joined())
            regions.append(GPUAssetRegion(label: label, source: source, offset: UInt64(start + 4),
                                          count: length, digest: digest))
            if attributes == 1 {
                guard length >= 4, try number(start + 4) <= limit else {
                    partial = true
                    rows[rows.count - 1] += " unpack=invalidSize"
                    continue
                }
                let size = try number(start + 4)
                rows[rows.count - 1] += " declaredUnpackedBytes=\(size)"
                regions.append(GPUAssetRegion(label: label + " → \(size) bytes (decoded)", source: source,
                                              offset: UInt64(start + 4), count: length, digest: digest,
                                              qtDecoder: .zlib))
            } else if attributes == 4 {
                guard canDecodeZstd else {
                    rows[rows.count - 1] += " unpack=zstdUnavailable"
                    partial = true
                    continue
                }
                regions.append(GPUAssetRegion(label: label + " (decoded)", source: source,
                                              offset: UInt64(start + 4), count: length, digest: digest,
                                              qtDecoder: .zstd))
            }
        }
        var facts = ["version = \(version)", "flags = \(flags)", "nodes = \(seen.count)", "files = \(rows.count)"]
        if embedded {
            // RCC has no total length. Only accept a contiguous tree reachable from the root.
            guard !rows.isEmpty, seen.max() == seen.count - 1 else { throw invalid }
            facts += ["archiveOffset = \(origin)", "archiveBytes = \(tree + seen.count * stride - origin)",
                      "scope = first embedded RCC within 64 MiB"]
            partial = true
        }
        return ArtifactInspection(format: "Qt RCC", groups: [
            .init(key: "header", rows: facts), .init(key: "members", rows: rows)
        ], incomplete: partial || seen.count != nodeCount || (data.endIndex - tree) % stride != 0, assetRegions: regions)
    }
}
