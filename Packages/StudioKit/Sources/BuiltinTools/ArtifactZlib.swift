import Foundation
import zlib

enum ArtifactZlib {
    static func decode(_ data: Data, size: Int) throws -> Data {
        guard (0...64 * 1024 * 1024).contains(size) else { throw CocoaError(.fileReadTooLarge) }
        var result = Data(count: max(1, size))
        var written = uLong(result.count)
        var consumed = uLong(data.count)
        let status = result.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                uncompress2(destination.bindMemory(to: Bytef.self).baseAddress, &written,
                            source.bindMemory(to: Bytef.self).baseAddress, &consumed)
            }
        }
        try Task.checkCancellation()
        guard status == Z_OK, written == size, consumed == data.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        result.count = size
        return result
    }
}
