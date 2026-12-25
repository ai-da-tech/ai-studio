import AgentKit
import Foundation

/// Codex's `account/read` and `account/rateLimits/read`. The shapes follow the app-server's v2 protocol
/// (`rateLimits.primary|secondary` with `usedPercent`, `windowDurationMins`, `resetsAt` in epoch seconds;
/// `credits`; `planType`); every field is optional here, as the protocol grows. Not checked against an installed
/// binary (none on the build machine), hence the tolerant reading and no reset: the method that consumes a reset
/// credit isn't verified, so `canReset` stays false.
enum CodexLimitsDecoder {
    static func decode(account: JSONValue?, limits: JSONValue) -> AgentAccountLimits {
        var result = AgentAccountLimits(agent: .codex, dashboard: URL(string: "https://chatgpt.com/codex/settings/usage"))
        let account = account?["account"]
        result.plan = account?["planType"]?.stringValue ?? limits["rateLimits"]?["planType"]?.stringValue
        // Several limits may come keyed by id; the plain `rateLimits` is the main one.
        let snapshot = limits["rateLimits"] ?? limits["rateLimitsByLimitId"]?["codex"] ?? .null
        for (key, name) in [("primary", nil), ("secondary", nil)] as [(String, String?)] {
            guard let window = snapshot[key], window != .null else { continue }
            let minutes = window["windowDurationMins"]?.intValue
            result.windows.append(LimitWindow(
                id: key, label: label(minutes: minutes, fallback: name ?? (key == "primary" ? String(localized: "Short window") : String(localized: "Weekly"))),
                usedPercent: window["usedPercent"]?.numberValue,
                resetsAt: window["resetsAt"]?.numberValue.map { Date(timeIntervalSince1970: $0) }))
        }
        if let credits = snapshot["credits"], credits != .null {
            if credits["unlimited"] == .bool(true) {
                result.credits = String(localized: "Unlimited credits")
            } else if credits["hasCredits"] == .bool(true), let balance = credits["balance"]?.stringValue ?? credits["balance"]?.numberValue.map({ String($0) }) {
                result.credits = String(localized: "Credits: \(balance)")
            }
        }
        if result.windows.isEmpty, result.credits == nil {
            result.state = .notAvailable(reason: String(localized: "Codex reported no limits for this login."))
        }
        return result
    }

    static func label(minutes: Int?, fallback: String) -> String {
        guard let minutes else { return fallback }
        switch minutes {
        case 300: return String(localized: "5 hours")
        case 10_080: return String(localized: "Weekly")
        case let value where value % 1_440 == 0: return String(localized: "\(value / 1_440) days")
        case let value where value % 60 == 0: return String(localized: "\(value / 60) hours")
        default: return String(localized: "\(minutes) minutes")
        }
    }
}

extension CodexAppServerSession: AgentLimitsProviding {
    public func readLimits() async throws -> AgentAccountLimits {
        let account = try? await request("account/read", .object([:]))
        if let account, account["account"] == .null || account["account"] == nil, account["requiresOpenaiAuth"] != .bool(false) {
            return AgentAccountLimits(agent: .codex, state: .signInAgain)
        }
        do {
            let limits = try await request("account/rateLimits/read", .object([:]))
            return CodexLimitsDecoder.decode(account: account, limits: limits)
        } catch let error as ACPConnection.RemoteError {
            // An API-key login has no plan allowance to read.
            return AgentAccountLimits(agent: .codex, state: .notAvailable(reason: error.message))
        }
    }
}
