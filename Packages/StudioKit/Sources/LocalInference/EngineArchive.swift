import CryptoKit
import Foundation
import Updates

/// The digest comes from the official release, never from the imported folder.
public struct EngineArchive: Sendable {
    public let release: ReleaseTool.Release
    let bytes: Data
    static let filename = "llama-macos-arm64.tar.gz"
    static let limit = 256 * 1024 * 1024

    private init(release: ReleaseTool.Release, bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= Self.limit,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == release.sha256 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.release = release
        self.bytes = bytes
    }

    public static func download(build: String, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> Self {
        let release = try await LlamaInstaller.release(tag: build, transport: transport)
        guard release.size <= limit else { throw CocoaError(.fileReadTooLarge) }
        let (bytes, response) = try await transport(URLRequest(url: release.archive))
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try Self(release: release, bytes: bytes)
    }

    public static func available(in folder: URL) -> Bool {
        let file = folder.appending(path: filename)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    public static func open(in folder: URL, build: String, transport: @escaping UpdateTransport = urlSessionUpdateTransport) async throws -> Self {
        guard available(in: folder) else { throw CocoaError(.fileReadCorruptFile) }
        let release = try await LlamaInstaller.release(tag: build, transport: transport)
        let handle = try FileHandle(forReadingFrom: folder.appending(path: filename))
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: limit + 1) else { throw CocoaError(.fileReadCorruptFile) }
        return try Self(release: release, bytes: bytes)
    }

    public var localTransport: UpdateTransport {
        { request in
            guard request.url == release.archive,
                  let response = HTTPURLResponse(url: release.archive, statusCode: 200, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badURL) }
            return (bytes, response)
        }
    }
}
