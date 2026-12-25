import Foundation

/// Stores configuration identities and outcomes, without the command, environment or terminal output.
public struct RunHistory: Codable, Sendable {
    public struct Item: Identifiable, Codable, Sendable {
        public let id: UUID
        public let configuration: String
        public let title: String
        public let started: Date
        public var result: Result
        public var finished: Date?
    }
    public enum Result: Codable, Sendable, Equatable {
        case running, stopped, failed, interrupted, exited(Int32)
    }
    public private(set) var items: [Item] = []
    public init() {}

    public mutating func begin(configuration: String, title: String, now: Date = .now) -> UUID {
        let item = Item(id: UUID(), configuration: configuration, title: title, started: now, result: .running)
        items.insert(item, at: 0)
        if items.count > 200, let index = items.lastIndex(where: { $0.result != .running }) { items.remove(at: index) }
        return item.id
    }

    public mutating func finish(_ id: UUID, result: Result, now: Date = .now) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].result == .running else { return }
        items[i].result = result
        items[i].finished = now
    }

    public mutating func recover() {
        for index in items.indices where items[index].result == .running { items[index].result = .interrupted }
    }

    public enum Filter: Sendable { case all, failures, recovered }

    public func matching(_ filter: Filter, query: String) -> [Item] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            guard term.isEmpty || item.title.localizedCaseInsensitiveContains(term) else { return false }
            switch filter {
            case .all: return true
            case .failures:
                switch item.result {
                case .failed, .interrupted: return true
                case .exited(let code): return code != 0
                default: return false
                }
            case .recovered: return recoveredAfterFailure(item)
            }
        }
    }

    public func recoveredAfterFailure(_ item: Item) -> Bool {
        guard item.result == .exited(0), let index = items.firstIndex(where: { $0.id == item.id }),
              let prior = items.dropFirst(index + 1).first(where: {
                  guard $0.configuration == item.configuration, let finish = $0.finished, finish <= item.started else { return false }
                  switch $0.result {
                  case .failed, .exited: return true
                  default: return false
                  }
              }) else { return false }
        switch prior.result {
        case .failed: return true
        case .exited(let code): return code != 0
        default: return false
        }
    }
}
