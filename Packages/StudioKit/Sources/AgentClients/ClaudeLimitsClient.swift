import AgentKit
import Environments
import Foundation

/// Claude's plan usage from the OAuth usage endpoint, with the token Claude Code keeps: the Keychain item
/// `Claude Code-credentials` on this Mac, `~/.claude/.credentials.json` on a Linux host (read through the host, the
/// request itself made from here). The token lives in a local variable for the one request: never logged, stored or
/// put on a command line.
public struct ClaudeLimitsClient: AgentLimitsProviding {
    let host: any ProjectHost
    let fetch: @Sendable (URLRequest) async throws -> (Data, Int, TimeInterval?)

    public init(host: any ProjectHost) {
        self.init(host: host) { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            return (data, http?.statusCode ?? 0, http?.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0) })
        }
    }

    init(host: any ProjectHost, fetch: @escaping @Sendable (URLRequest) async throws -> (Data, Int, TimeInterval?)) {
        self.host = host
        self.fetch = fetch
    }

    static let usage = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let dashboard = URL(string: "https://claude.ai/settings/usage")

    public func readLimits() async throws -> AgentAccountLimits {
        guard let login = try await credentials() else { return AgentAccountLimits(agent: .claude, state: .signInAgain, dashboard: Self.dashboard) }
        var request = URLRequest(url: Self.usage)
        request.setValue("Bearer \(login.token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 20
        let (data, status, retryAfter) = try await fetch(request)
        switch status {
        case 200:
            var limits = Self.decode(data)
            limits.plan = login.plan
            return limits
        case 401, 403:
            return AgentAccountLimits(agent: .claude, state: .signInAgain, dashboard: Self.dashboard)
        case 429:
            let wait = retryAfter.map { String(localized: "Rate limited, try again in \(Int($0.rounded(.up))) s.") }
                ?? String(localized: "Rate limited, try again later.")
            return AgentAccountLimits(agent: .claude, state: .notAvailable(reason: wait), dashboard: Self.dashboard)
        default:
            return AgentAccountLimits(agent: .claude, state: .notAvailable(reason: String(localized: "Claude's usage answered \(status).")), dashboard: Self.dashboard)
        }
    }

    /// The OAuth access token from Claude Code's credentials, or nil when there is none.
    func credentials() async throws -> (token: String, plan: String?)? {
        var stored: Data?
        if host is LocalHost {
            let found = try? await host.run(#"security find-generic-password -s "Claude Code-credentials" -w"#, in: "/tmp", timeout: .seconds(10))
            if let found, found.status == 0 { stored = Data(found.output.trimmingCharacters(in: .whitespacesAndNewlines).utf8) }
        }
        if stored == nil {
            let home = try await host.run(#"printf %s "$HOME""#, in: "/", timeout: .seconds(10))
            let folder = home.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if home.status == 0, !folder.isEmpty { stored = try? await host.read(folder + "/.claude/.credentials.json") }
        }
        guard let stored else { return nil }
        return Self.credentials(in: stored)
    }

    static func token(in data: Data) -> String? { credentials(in: data)?.token }

    static func credentials(in data: Data) -> (token: String, plan: String?)? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        guard let oauth = json["claudeAiOauth"], let token = oauth["accessToken"]?.stringValue, !token.isEmpty else { return nil }
        return (token, oauth["subscriptionType"]?.stringValue?.capitalized)
    }

    /// `{five_hour: {utilization, resets_at}, seven_day, seven_day_opus, seven_day_sonnet, extra_usage}`; utilization is a percent.
    static func decode(_ data: Data) -> AgentAccountLimits {
        var result = AgentAccountLimits(agent: .claude, dashboard: dashboard)
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data), json.objectValue != nil else {
            result.state = .notAvailable(reason: String(localized: "Claude's usage could not be read."))
            return result
        }
        for (key, label) in [("five_hour", String(localized: "5 hours")), ("seven_day", String(localized: "Weekly")), ("seven_day_sonnet", String(localized: "Weekly (Sonnet)")), ("seven_day_opus", String(localized: "Weekly (Opus)"))] {
            guard let window = json[key], window != .null else { continue }
            result.windows.append(LimitWindow(id: key, label: label, usedPercent: window["utilization"]?.numberValue,
                                              resetsAt: window["resets_at"]?.stringValue.flatMap(parseDate)))
        }
        if let extra = json["extra_usage"], extra["is_enabled"] == .bool(true) {
            if let used = extra["used_credits"]?.numberValue, let limit = extra["monthly_limit"]?.numberValue {
                result.credits = String(localized: "Extra usage: \(Int(used)) of \(Int(limit))")
            } else {
                result.credits = String(localized: "Extra usage is on")
            }
        }
        if result.windows.isEmpty { result.state = .notAvailable(reason: String(localized: "Claude reported no limits for this login.")) }
        return result
    }

    static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
