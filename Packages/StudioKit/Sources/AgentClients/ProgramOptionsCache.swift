import Foundation

/// The models, thought levels and modes a coding program (Cursor, Kiro, OpenCode…) reported when its last ACP session
/// started, kept per program and host: programs list them only once running, so Setup shows what the last session
/// reported and a role's session sets the choice made there.
public struct ProgramOptionsCache: Sendable {
    public struct Snapshot: Sendable, Equatable, Codable {
        public var options: [AgentConfigOption]
        public var recorded: Date

        public var models: [AgentConfigOption.Choice] { options.first { $0.category == "model" }?.choices ?? [] }
        /// What the program calls how hard it thinks.
        public var efforts: [AgentConfigOption.Choice] { options.first { $0.category == "thought_level" }?.choices ?? [] }
        /// How to show a thought level: the program's name for it, else its value made readable ("xhigh" is "Xhigh").
        public func effortName(_ value: String) -> String {
            if let name = efforts.first(where: { $0.value == value })?.name, !name.isEmpty, name != value { return name }
            return Self.readable(value)
        }

        /// A raw value as words: separators become spaces and the first letter is a capital.
        public static func readable(_ value: String) -> String {
            let words = value.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
                .trimmingCharacters(in: .whitespaces)
            return words.prefix(1).uppercased() + words.dropFirst()
        }

        public var modes: [AgentConfigOption.Choice] { options.first { $0.isMode }?.choices ?? [] }
    }

    private nonisolated(unsafe) let defaults: UserDefaults
    private let key: String

    public static let standard = ProgramOptionsCache()

    public init(defaults: UserDefaults = .standard, key: String = "ProgramOptions.v1") {
        self.defaults = defaults
        self.key = key
    }

    /// What was read last, so a view asking again and again doesn't decode it each time.
    private final class Memo: @unchecked Sendable {
        let lock = NSLock()
        var value: [String: Snapshot]?
    }
    private let memo = Memo()

    private var all: [String: Snapshot] {
        memo.lock.lock()
        defer { memo.lock.unlock() }
        return readLocked()
    }

    private func readLocked() -> [String: Snapshot] {
        if let value = memo.value { return value }
        let value = (defaults.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Snapshot].self, from: $0) } ?? [:]
        memo.value = value
        return value
    }

    private static func name(_ program: CLIAgent, _ host: String) -> String { program.rawValue + "|" + host }

    /// Keeps what a session reported; keep all selectable settings, including program-specific ones.
    /// Nothing is kept when the program reported none of them, so an earlier report stays.
    public func record(_ options: [AgentConfigOption], program: CLIAgent, host: String, at date: Date = Date()) {
        let kept = options.filter { !$0.choices.isEmpty }
        guard !kept.isEmpty else { return }
        update(program, host: host, snapshot: Snapshot(options: kept, recorded: date))
    }

    public func invalidate(program: CLIAgent, host: String) {
        update(program, host: host, snapshot: nil)
    }

    private func update(_ program: CLIAgent, host: String, snapshot: Snapshot?) {
        memo.lock.lock()
        defer { memo.lock.unlock() }
        var list = readLocked()
        list[Self.name(program, host)] = snapshot
        memo.value = list
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }

    /// What the program reported on the host.
    public func snapshot(program: CLIAgent, host: String) -> Snapshot? { all[Self.name(program, host)] }

    /// What the program reported last, on whichever host: for Setup, which has no host of its own.
    public func latest(program: CLIAgent) -> Snapshot? {
        all.filter { $0.key.hasPrefix(program.rawValue + "|") }.values.max { $0.recorded < $1.recorded }
    }
}
