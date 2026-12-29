#if DEBUG && targetEnvironment(simulator) && os(iOS)
import Foundation

/// Keep one client for each foreground session. Poll from a cancellable SwiftUI task.
public actor StudioSimulatorClient {
    public struct Advertisement: Decodable, Sendable {
        public let identifier: UUID
        public let name: String?
        public let rssi: Int
        public let services: [String]
    }

    private let session = UUID().uuidString
    private let root = URL(fileURLWithPath: NSHomeDirectory())
    private var heartbeat = Date.distantPast
    private var request: URL { root.appendingPathComponent(".studio-request") }

    public init() {}

    public func poll() throws -> (jpeg: Data?, bluetooth: Advertisement?, notification: Data?) {
        if Date().timeIntervalSince(heartbeat) >= 1 {
            try Data(session.utf8).write(to: request, options: .atomic)
            heartbeat = Date()
        }
        func sample(_ kind: String) -> Data? {
            let url = root.appendingPathComponent(".studio-\(session).\(kind)")
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  abs(modified.timeIntervalSinceNow) < 5 else { return nil }
            return try? Data(contentsOf: url)
        }
        let event = sample("bluetooth").flatMap { try? JSONDecoder().decode(Advertisement.self, from: $0) }
        return (sample("jpeg"), event, sample("notification"))
    }

    public func stop() {
        if (try? Data(contentsOf: request)) == Data(session.utf8) { try? FileManager.default.removeItem(at: request) }
        heartbeat = .distantPast
    }
}
#endif
