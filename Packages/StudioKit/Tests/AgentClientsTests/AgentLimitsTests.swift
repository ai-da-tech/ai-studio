@testable import AgentClients
import AgentKit
import Environments
import Foundation
import Testing

@Suite struct AgentLimitsTests {
    @Test func manualBalanceNeverSchedulesAndNewChecksDeferRefresh() {
        let now = Date(timeIntervalSince1970: 5000)
        #expect(BalanceRefresh.manual.delay(after: nil, now: now) == nil)
        #expect(BalanceRefresh.manual.delay(after: .distantPast, now: now) == nil)
        #expect(BalanceRefresh.quarterHour.delay(after: nil, now: now) == 0)
        #expect(BalanceRefresh.quarterHour.delay(after: now.addingTimeInterval(-899), now: now) == 1)
        #expect(BalanceRefresh.quarterHour.delay(after: now.addingTimeInterval(-900), now: now) == 0)
        #expect(BalanceRefresh.halfHour.delay(after: now, now: now) == 1800)
        #expect(BalanceRefresh.hourly.delay(after: now.addingTimeInterval(-5), now: now) == 3595)
    }

    @Test func codexRateLimitsAreDecoded() throws {
        let limits = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1800000000},
        "secondary":{"usedPercent":60.5,"windowDurationMins":10080,"resetsAt":1800500000},
        "credits":{"hasCredits":true,"unlimited":false,"balance":"12"},"planType":"plus"}}
        """.utf8))
        let account = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"account":{"type":"chatgpt","planType":"pro"},"requiresOpenaiAuth":true}"#.utf8))
        let result = CodexLimitsDecoder.decode(account: account, limits: limits)
        #expect(result.state == .available)
        #expect(result.plan == "pro")
        #expect(result.windows.map(\.label) == ["5 hours", "Weekly"])
        #expect(result.windows[1].usedPercent == 60.5)
        #expect(result.windows[0].leftPercent == 75)
        #expect(result.windows[0].resetsAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(result.credits?.contains("12") == true)
    }

    @Test func codexWithoutLimitsIsNotAvailable() throws {
        let result = CodexLimitsDecoder.decode(account: nil, limits: .object([:]))
        #expect(result.state != .available)
    }

    @Test func claudeUsageIsDecoded() {
        let data = Data("""
        {"five_hour":{"utilization":12.0,"resets_at":"2026-12-24T15:00:00.123456+00:00"},
        "seven_day":{"utilization":40,"resets_at":"2026-12-28T10:00:00Z"},"seven_day_opus":null,
        "seven_day_sonnet":{"utilization":5,"resets_at":null},
        "extra_usage":{"is_enabled":true,"monthly_limit":2000,"used_credits":150,"utilization":7.5},"future":1}
        """.utf8)
        let result = ClaudeLimitsClient.decode(data)
        #expect(result.windows.map(\.id) == ["five_hour", "seven_day", "seven_day_sonnet"])
        #expect(result.windows[0].usedPercent == 12)
        #expect(result.windows[0].resetsAt != nil)
        #expect(result.windows[2].resetsAt == nil)
        #expect(result.credits != nil)
        #expect(ClaudeLimitsClient.decode(Data("[]".utf8)).state != .available)
    }

    @Test func claudePlanComesFromTheSameLogin() {
        let data = Data(#"{"claudeAiOauth":{"accessToken":"abc","subscriptionType":"max"}}"#.utf8)
        #expect(ClaudeLimitsClient.credentials(in: data)?.plan == "Max")
        #expect(ClaudeLimitsClient.credentials(in: Data(#"{"claudeAiOauth":{"subscriptionType":"max"}}"#.utf8)) == nil)
    }

    @Test func claudeTokenIsTakenFromCredentials() {
        let json = Data(#"{"claudeAiOauth":{"accessToken":"abc","refreshToken":"r"}}"#.utf8)
        #expect(ClaudeLimitsClient.token(in: json) == "abc")
        #expect(ClaudeLimitsClient.token(in: Data("{}".utf8)) == nil)
        #expect(ClaudeLimitsClient.token(in: Data("nope".utf8)) == nil)
    }

    @Test func claudeRefusedTokenAsksToSignInAgain() async throws {
        struct Host: ProjectHost {
            var identity: String { "fake" }
            func run(_ command: String, in folder: String, timeout: Duration) async throws -> CommandOutput { CommandOutput(status: 0, output: "/home/x") }
            func run(_ command: String, in folder: String, timeout: Duration, limit: Int) async throws -> CommandOutput { try await run(command, in: folder, timeout: timeout) }
            func read(_ path: String) async throws -> Data { Data(#"{"claudeAiOauth":{"accessToken":"t"}}"#.utf8) }
            func write(_ data: Data, to path: String) async throws {}
            func list(_ folder: String) async throws -> [String] { [] }
            func start(_ script: String, in folder: String) -> RunningCommand { fatalError() }
            func launch(_ command: String, in folder: String) -> ProcessLaunch { fatalError() }
            func tunnel(to address: String, port: Int) -> ProcessLaunch? { nil }
        }
        for status in [401, 403] {
            let client = ClaudeLimitsClient(host: Host()) { request in
                #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
                return (Data(), status, nil)
            }
            #expect(try await client.readLimits().state == .signInAgain)
        }
        let limited = try await ClaudeLimitsClient(host: Host()) { _ in (Data(), 429, 30) }.readLimits()
        guard case .notAvailable(let reason) = limited.state else { Issue.record("429 must not ask to sign in"); return }
        #expect(reason.contains("30"))
        let noHeader = try await ClaudeLimitsClient(host: Host()) { _ in (Data(), 429, nil) }.readLimits()
        #expect(noHeader.state != .signInAgain)
        #expect(ClaudeLimitsClient(host: Host()) { _ in (Data("{}".utf8), 500, nil) }.canReset == false)
    }

    @Test func kiroUsageTextIsParsedOrKeptRaw() {
        var result = AgentAccountLimits(agent: .kiro)
        CLILimitsReader.parseKiro("Plan: Kiro Pro\nCredits: 250.5 of 1000 used\nResets on 2026-12-31", into: &result)
        #expect(result.plan == "Kiro Pro")
        #expect(result.windows.first?.usedPercent == 25.05)
        #expect(result.windows.first?.resetsAt != nil)
        var raw = AgentAccountLimits(agent: .kiro)
        CLILimitsReader.parseKiro("Something else entirely", into: &raw)
        #expect(raw.windows.isEmpty)
        #expect(raw.rawText == "Something else entirely")
    }

    @Test func cacheAsksOnceWithinItsLifetime() async throws {
        let cache = AgentAccountLimitsCache(lifetime: 60)
        let count = Counter()
        let read: @Sendable () async throws -> AgentAccountLimits = { await count.bump(); return AgentAccountLimits(agent: .claude) }
        _ = try await cache.limits(for: .claude, read: read)
        _ = try await cache.limits(for: .claude, read: read)
        #expect(await count.value == 1)
        _ = try await cache.limits(for: .claude, refresh: true, read: read)
        #expect(await count.value == 2)
    }
}

private actor Counter {
    var value = 0
    func bump() { value += 1 }
}
