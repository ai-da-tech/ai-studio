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

    public func recoveredAfterFailure(_ item: Item) -> Bool {
        guard item.result == .exited(0), let index = items.firstIndex(where: { $0.id == item.id }),
              let prior = items.dropFirst(index + 1).first(where: { $0.configuration == item.configuration }) else { return false }
        switch prior.result {
        case .failed: return true
        case .exited(let code): return code != 0
        default: return false
        }
    }
}
