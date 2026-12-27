import CryptoKit
import Foundation

/// Local files only. Each revision is atomic and contains the file's original bytes.
public actor LocalHistory {
    public static let shared = LocalHistory(root: URL.applicationSupportDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "AIStudio").appending(path: "LocalHistory"))
    public static let preference = "editor.localHistory"
    public struct Version: Identifiable, Codable, Sendable {
        public let id: UUID
        public let date: Date
        public let label: String?
        public let text: String
    }
    let root: URL
    public init(root: URL) { self.root = root }
    private func folder(_ url: URL) -> URL {
        let name = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: name)
    }
    private func entries(_ url: URL) throws -> [URL] {
        let dir = folder(url)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    private func decode(_ file: URL) throws -> Version? {
        let data = try Data(contentsOf: file)
        do { return try PropertyListDecoder().decode(Version.self, from: data) }
        catch is DecodingError { return nil }
    }
    public func versions(_ url: URL) throws -> [Version] { try read(url).versions }
    public func read(_ url: URL) throws -> (versions: [Version], hasDamage: Bool) {
        let files = try entries(url)
        let versions = try files.compactMap(decode)
        return (versions, versions.count != files.count)
    }
    public func record(_ url: URL, text: String, label: String? = nil) throws {
        guard url.isFileURL, text.utf8.count <= 1_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let previous = try entries(url)
        if label == nil, let first = previous.first, try decode(first)?.text.utf8.elementsEqual(text.utf8) == true { return }
        var directory = folder(url)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let item = Version(id: UUID(), date: Date(), label: label, text: text)
        let path = directory.appending(path: "\(Int64(item.date.timeIntervalSince1970 * 1_000_000))-\(item.id).plist")
        try PropertyListEncoder().encode(item).write(to: path, options: .atomic)
        for file in previous.dropFirst(29) { try FileManager.default.removeItem(at: file) }
    }
    public func clear(_ url: URL) throws {
        let directory = folder(url)
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
}
