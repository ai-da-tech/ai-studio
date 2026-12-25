import Foundation

public enum OpenCodeConfiguration {
    public static let account = "opencode.local.configuration"

    public enum Failure: Error { case invalidObject, invalidProvider, truncatedKey, tooLarge }

    public static func readDraft(from url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 65537) ?? Data()
        guard bytes.count <= 65536 else { throw Failure.tooLarge }
        guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.invalidObject }
        do { return try validated(text) }
        catch Failure.truncatedKey { return text }
    }

    public static func export(_ text: String, to url: URL) throws {
        let bytes = Data(try validated(text).utf8)
        let temporary = url.deletingLastPathComponent().appending(path: UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.close()
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Keep extension fields intact. OpenCode owns the full schema.
    public static func validated(_ text: String) throws -> String {
        guard text.utf8.count <= 64 * 1024 else { throw Failure.tooLarge }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw Failure.invalidObject
        }
        if let raw = object["provider"] {
            guard let providers = raw as? [String: [String: Any]] else { throw Failure.invalidProvider }
            for provider in providers.values {
                guard let rawOptions = provider["options"] else { continue }
                guard let options = rawOptions as? [String: Any] else { throw Failure.invalidProvider }
                if let key = options["apiKey"] as? String, key.contains("…") || key.contains("...") {
                    throw Failure.truncatedKey
                }
            }
        }
        return text
    }
}
