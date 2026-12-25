import Foundation

/// Use an existing local zstd installation. No shell, download, or broker-controlled arguments.
enum KafkaZstandard {
    static var executable: String? {
        ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func decode(_ data: Data, limit: Int = 64 * 1024 * 1024) throws -> Data {
        guard let executable else { throw KafkaCodecError(message: "zstd unavailable") }
        guard !data.isEmpty, data.count <= limit else { throw KafkaCodecError(message: "Invalid zstd batch size") }
        // An unlinked input file avoids blocking a pipe while the decoder is writing its output.
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw KafkaCodecError(message: "Cannot prepare zstd input") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        try FileManager.default.removeItem(at: url)
        try input.write(contentsOf: data)
        try input.seek(toOffset: 0)
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = ["-qdc", "--memory=64MB"]
        process.environment = [:]
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        var result = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            guard chunk.count <= limit - result.count else { throw KafkaCodecError(message: "Oversized zstd batch") }
            result.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw KafkaCodecError(message: "Invalid zstd batch") }
        return result
    }
}
