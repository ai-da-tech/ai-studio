import Foundation

/// A snapshot, so a change on disk cannot silently change an agent's instructions.
public struct InstructionFile: Codable, Hashable, Sendable, Identifiable {
    public let name: String
    public let text: String
    public var id: String { name }

    public enum Problem: Error { case invalid, tooLarge }

    public init(contentsOf url: URL) throws {
        guard ["md", "markdown"].contains(url.pathExtension.lowercased()),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw Problem.invalid }
        let limit = 128 * 1024
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw Problem.tooLarge }
        guard var body = String(data: bytes, encoding: .utf8), !body.contains("\0") else { throw Problem.invalid }
        if body.first == "\u{FEFF}" { body.removeFirst() }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem.invalid }
        name = url.lastPathComponent
        text = body
    }

    public static func combined(_ instructions: String, files: [Self]) -> String {
        ([instructions] + files.map { "## \($0.name)\n\n\($0.text)" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
