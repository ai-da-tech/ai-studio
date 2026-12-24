import Foundation
import Observation

@MainActor @Observable public final class EditorSession {
    public struct Place: Codable, Hashable, Sendable {
        public let url: URL
        public let line: Int
        public let column: Int
        public init(_ url: URL, _ line: Int, _ column: Int) {
            self.url = url
            self.line = line
            self.column = column
        }
    }

    public struct State: Codable, Equatable, Sendable {
        public var tabs: [URL] = []
        public var active: URL?
        public var pinned: Set<URL> = []
        public var secondary: [URL] = []
        public var hidden: Set<URL> = []
        public var other: URL?
        public var vertical = false
        public var recent: [URL] = []
        public var edits: [Place] = []
        public var bookmarks: [Place] = []
        public var cursors: [URL: Place] = [:]
        public init() {}
    }
    public var state = State() { didSet { schedule() } }
    public private(set) var key: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    public init() {}
    public func load(_ key: String) {
        guard self.key != key else { return }
        flush()
        self.key = key
        state = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }
    public func visit(_ url: URL) {
        guard state.recent.first != url else { return }
        state.recent = [url] + state.recent.filter { $0 != url }.prefix(59)
    }
    public func edit(_ place: Place) {
        guard state.edits.first != place else { return }
        state.edits = [place] + state.edits.filter { $0.url != place.url || $0.line != place.line }.prefix(79)
    }
    public func toggle(_ place: Place) {
        if let index = state.bookmarks.firstIndex(where: { $0.url == place.url && $0.line == place.line }) {
            state.bookmarks.remove(at: index)
        } else { state.bookmarks.insert(place, at: 0) }
    }
    private func schedule() {
        guard key != nil else { return }
        task?.cancel()
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flush()
        }
    }
    public func flush() {
        task?.cancel()
        if let key, let data = try? JSONEncoder().encode(state) { UserDefaults.standard.set(data, forKey: key) }
    }
}
