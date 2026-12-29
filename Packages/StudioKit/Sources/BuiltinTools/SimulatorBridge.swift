import Foundation

/// A short-lived mailbox inside the selected simulator app's data container.
/// No path components are supplied by the client. Only the latest sample is retained.
public struct SimulatorBridge: Sendable {
    let root: URL
    let session: UUID

    public static func pair(device: String, bundle: String) async throws -> Self {
        guard UUID(uuidString: device) != nil, bundle.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.-]+/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let result = try await Simctl.run(["get_app_container", device, bundle, "data"])
        let path = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, path.hasPrefix("/"), !path.contains("\n"),
              UUID(uuidString: URL(fileURLWithPath: path).lastPathComponent) != nil else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Self(root: URL(fileURLWithPath: path))
    }

    init(root: URL) throws {
        self.root = root
        session = try Self.request(root)
    }

    private static func request(_ root: URL) throws -> UUID {
        let url = root.appendingPathComponent(".studio-request")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              abs(Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)) < 5,
              let data = try handle.read(upToCount: 37), data.count == 36,
              let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return id
    }

    public enum Sample: String, CaseIterable, Sendable { case jpeg, bluetooth, notification }

    func file(_ kind: Sample) -> URL {
        root.appendingPathComponent(".studio-\(session.uuidString).\(kind.rawValue)")
    }

    public var connected: Bool { (try? Self.request(root)) == session }

    public func publish(_ bytes: Data, as kind: Sample) throws {
        guard connected else { throw CocoaError(.userCancelled) }
        try bytes.write(to: file(kind), options: .atomic)
    }

    public func clear() {
        for kind in Sample.allCases { _ = unlink(file(kind).path) }
    }
}
