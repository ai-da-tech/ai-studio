import Foundation

/// A snapshot of a file explicitly chosen for a tracker upload.
public struct TrackerUpload: Sendable {
    public let name: String
    public let data: Data
    public static let limit = 20_000_000

    public init(name: String, data: Data) throws {
        guard !name.isEmpty, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\\""))) == nil
        else { throw CocoaError(.fileWriteInvalidFileName) }
        guard data.count <= Self.limit else { throw CocoaError(.fileReadTooLarge) }
        self.name = name
        self.data = data
    }

    public static func read(_ url: URL) async throws -> Self {
        try await Task.detached {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = Data()
            while let chunk = try handle.read(upToCount: min(262144, limit + 1 - data.count)), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            }
            return try Self(name: url.lastPathComponent, data: data)
        }.value
    }
}

public protocol TrackerUploader: Sendable {
    func upload(_ file: TrackerUpload, to reference: String) async throws
}

extension JiraRESTWriter: TrackerUploader {
    public func upload(_ file: TrackerUpload, to reference: String) async throws {
        guard reference.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*-[0-9]+|[0-9]+/) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        let boundary = UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(file.name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body.append(file.data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let reply = try await client.send("rest/api/3/issue/\(reference)/attachments", query: [], body: body,
                                  contentType: "multipart/form-data; boundary=\(boundary)", headers: ["X-Atlassian-Token": "no-check"])
        guard let attachments = reply as? [[String: Any]], attachments.count == 1,
              let attachment = attachments.first, attachment["filename"] as? String == file.name,
              attachment["size"] as? Int == file.data.count,
              let id = attachment["id"] as? String, !id.isEmpty else {
            throw TaskSourceError(String(localized: "Jira did not confirm the attachment. Check the issue before uploading again to avoid duplicates."))
        }
    }
}
