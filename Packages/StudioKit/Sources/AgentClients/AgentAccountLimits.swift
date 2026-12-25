import AgentKit
import Environments
import Foundation

/// One usage window of an agent's plan: the 5-hour or weekly allowance, with how much of it is spent.
public struct LimitWindow: Sendable, Equatable, Identifiable {
    public var id: String
    /// "5 hours", "Weekly", "Weekly (Opus)": what the window is called to the user.
    public var label: String
    /// 0...100; nil when the engine reports no figure.
    public var usedPercent: Double?
    public var resetsAt: Date?

    public init(id: String, label: String, usedPercent: Double?, resetsAt: Date? = nil) {
        self.id = id
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    public var leftPercent: Double? { usedPercent.map { max(0, 100 - $0) } }
}

/// What an engine says about the account's allowance. Never holds a token or other credential.
public struct AgentAccountLimits: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case available
        /// The login is gone or refused: the user signs in again.
        case signInAgain
        /// The engine has no way to read it (or it can't be reached); `reason` says why.
        case notAvailable(reason: String)
    }

    public var agent: CLIAgent
    public var state: State
    public var plan: String?
    public var windows: [LimitWindow]
    /// Credits left or extra usage, as the engine words it.
    public var credits: String?
    /// Plain text the engine printed, shown when it couldn't be taken apart.
    public var rawText: String?
    /// Where the user sees the usage themselves.
    public var dashboard: URL?
    /// How many reset credits can still be used; nil where the engine has none or doesn't say.
    public var resetsAvailable: Int?
    public var fetchedAt: Date

    public init(agent: CLIAgent, state: State = .available, plan: String? = nil, windows: [LimitWindow] = [], credits: String? = nil,
                rawText: String? = nil, dashboard: URL? = nil, resetsAvailable: Int? = nil, fetchedAt: Date = Date()) {
        self.agent = agent
        self.state = state
        self.plan = plan
        self.windows = windows
        self.credits = credits
        self.rawText = rawText
        self.dashboard = dashboard
        self.resetsAvailable = resetsAvailable
        self.fetchedAt = fetchedAt
    }
}

/// An engine that can tell its account's limits. Reads happen on demand only, never at start.
public protocol AgentLimitsProviding: Sendable {
    func readLimits() async throws -> AgentAccountLimits
    /// Whether the engine has a reset the user may use; the control is hidden when false.
    var canReset: Bool { get }
    /// Uses one reset. Throws where `canReset` is false.
    func resetLimits() async throws
}

extension AgentLimitsProviding {
    public var canReset: Bool { false }
    public func resetLimits() async throws {
        throw HostFailure(String(localized: "This agent has no limit reset."))
    }
}

/// Manual by default. A manual check also postpones the next scheduled read.
public enum BalanceRefresh: Int, Sendable {
    case manual = 0, quarterHour = 15, halfHour = 30, hourly = 60

    public func delay(after lastCheck: Date?, now: Date = .now) -> TimeInterval? {
        guard self != .manual else { return nil }
        guard let lastCheck else { return 0 }
        let interval = TimeInterval(rawValue * 60)
        return max(0, interval - max(0, now.timeIntervalSince(lastCheck)))
    }
}

/// Keeps a read for a while, so the button pressed twice asks once.
public actor AgentAccountLimitsCache {
    private var kept: [CLIAgent: AgentAccountLimits] = [:]
    private let lifetime: TimeInterval
    public init(lifetime: TimeInterval = 60) { self.lifetime = lifetime }

    public func limits(for agent: CLIAgent, refresh: Bool = false, now: Date = Date(),
                       read: @Sendable () async throws -> AgentAccountLimits) async throws -> AgentAccountLimits {
        if !refresh, let found = kept[agent], now.timeIntervalSince(found.fetchedAt) < lifetime { return found }
        let fresh = try await read()
        kept[agent] = fresh
        return fresh
    }
}

extension CLIAgent {
    /// The provider of this engine's limits on `host`. Codex needs its running app-server (`CodexAppServerSession`
    /// conforms itself), so it isn't made here.
    public func limitsProvider(on host: any ProjectHost) -> (any AgentLimitsProviding)? {
        switch self {
        case .claude: ClaudeLimitsClient(host: host)
        case .codex: nil
        case .cursor, .kiro, .opencode: CLILimitsReader(agent: self, host: host)
        }
    }
}
